#!/usr/bin/env perl
use strict;
use warnings;
use File::Basename qw(dirname);
use Cwd qw(abs_path);
use lib abs_path(dirname(__FILE__) . '/lib');
use OmniFlow::TestMocks;

my $base_token = 'PLUGIN_OMNIFLOW_DSTM';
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
    $got = '' unless defined $got;
    $exp = '' unless defined $exp;
    ok($got eq $exp, "$name (got='$got', expected='$exp')");
}

# 1. Profile ID sanitization & rejectType normalization
is(Plugins::OmniFlow::Plugin::_sanitizeProfileId('  Night Flow! '), 'night_flow', 'sanitizeProfileId trims and slugs');
is(Plugins::OmniFlow::Plugin::_normalizeRejectType('tracks'), 'tracks', 'normalizeRejectType accepts tracks');
is(Plugins::OmniFlow::Plugin::_normalizeRejectType('min'), 'min', 'normalizeRejectType accepts min');
is(Plugins::OmniFlow::Plugin::_normalizeRejectType('mbytes'), 'mbytes', 'normalizeRejectType accepts mbytes');
is(Plugins::OmniFlow::Plugin::_normalizeRejectType('artist'), 'tracks', 'normalizeRejectType maps legacy artist to tracks');
is(Plugins::OmniFlow::Plugin::_normalizeRejectType('unknown'), 'tracks', 'normalizeRejectType defaults invalid values to tracks');

# 2. Local URL guard & path translation
ok(Plugins::OmniFlow::Plugin::_isLocalFileUrl('file:///music/Jazz/track.flac'), 'isLocalFileUrl accepts file://');
ok(!Plugins::OmniFlow::Plugin::_isLocalFileUrl('spotify:track:12345'), 'isLocalFileUrl rejects spotify: URI');
ok(!Plugins::OmniFlow::Plugin::_isLocalFileUrl('https://stream.example/radio.mp3'), 'isLocalFileUrl rejects https:// stream');
is(Plugins::OmniFlow::Plugin::_translatePath('/music/Jazz/a.flac', '/music', '/mnt/music'), '/mnt/music/Jazz/a.flac', 'translatePath rewrites root prefix');

# 3. Seed resolution from getMixableProperties id hashes & remote stream filtering
my $local = MockTrack->new(id => 42, url => 'file:///music/Jazz/01.flac', title => 'Local', artist => 'Artist');
my $remote = MockTrack->new(id => 99, url => 'spotify:track:abc', title => 'Remote', artist => 'Stream');
$main::TRACKS_BY_ID{42} = $local;
$main::TRACKS_BY_URL{$local->url} = $local;
$main::TRACKS_BY_URL{$remote->url} = $remote;

my $resolved_from_id = Plugins::OmniFlow::Plugin::_resolveTrackObject({ id => 42, title => 'Local' });
ok($resolved_from_id && $resolved_from_id->url eq $local->url, 'resolveTrackObject resolves id-only hash');

my $client = MockClient->new('aa:bb:cc:dd:ee:01');
$main::CURRENT_TRACK = $remote;
@main::PLAYLIST_ITEMS = ($remote);
@main::MIXABLE_PROPS = ({ id => 42, artist => 'Artist', title => 'Local' });
my $seeds = Plugins::OmniFlow::Plugin::_collectSeedTracks($client);
is(scalar(@$seeds), 1, 'collectSeedTracks skips remote seed and falls back to getMixableProperties id');
is($seeds->[0]->url, $local->url, 'collectSeedTracks returns resolved local track');

# 4. debugLogging updates BOTH logger->level() AND setLogLevelForCategory(),
#    while init with debugLogging=0 preserves an active --debug override
$main::PREFS{debugLogging} = 1;
Plugins::OmniFlow::Plugin::_applyLogLevel();
is($main::LAST_LOG_LEVEL, 'DEBUG', 'applyLogLevel enables DEBUG when debugLogging is on');
is($main::LAST_CATEGORY_NAME, 'plugin.omniflow', 'applyLogLevel updates plugin log category');
is($main::LAST_CATEGORY_LOG_LEVEL, 'DEBUG', 'applyLogLevel persists DEBUG in category config');
$main::PREFS{debugLogging} = 0;
Plugins::OmniFlow::Plugin::_applyLogLevel();
is($main::LAST_LOG_LEVEL, 'INFO', 'applyLogLevel resets to INFO when debugLogging transitions 1 -> 0');
is($main::LAST_CATEGORY_LOG_LEVEL, 'INFO', 'applyLogLevel persists INFO in category config');
$main::LAST_LOG_LEVEL = 'DEBUG';
$main::LAST_CATEGORY_LOG_LEVEL = 'DEBUG';
Plugins::OmniFlow::Plugin::_applyLogLevel(1);
is($main::LAST_LOG_LEVEL, 'DEBUG', 'applyLogLevel(init) preserves CLI --debug override when debugLogging is off');
is($main::LAST_CATEGORY_LOG_LEVEL, 'DEBUG', 'applyLogLevel(init) does not overwrite category config when debugLogging is off');

# 5. Reconcile client pointing to deleted profile
@main::CLIENTS = ($client);
$main::CLIENT_PREFS{'aa:bb:cc:dd:ee:01'}{provider} = 'PLUGIN_OMNIFLOW_PROFILE_DELETED';
Plugins::OmniFlow::Plugin::_reconcileClientProfiles();
is($main::CLIENT_PREFS{'aa:bb:cc:dd:ee:01'}{provider}, $base_token, 'reconcileClientProfiles resets deleted profile token');

# 6. dontStopTheMusic & _runGuarded always call cb once with [] on exception
my $cb_calls = 0;
my $cb_urls;
{
    no warnings 'redefine';
    local *Plugins::OmniFlow::Plugin::_getEffectiveProfile = sub { die "boom" };
    Plugins::OmniFlow::Plugin::dontStopTheMusic($client, sub {
        my ($c, $urls) = @_;
        $cb_calls++;
        $cb_urls = $urls;
    });
}
is($cb_calls, 1, 'dontStopTheMusic invokes callback exactly once on exception');
ok(ref $cb_urls eq 'ARRAY' && @$cb_urls == 0, 'dontStopTheMusic returns empty list on exception');

my $async_cb_calls = 0;
my $async_cb_urls;
my $async_state = {
    client    => $client,
    finalized => 0,
    cb        => sub {
        my ($c, $urls) = @_;
        $async_cb_calls++;
        $async_cb_urls = $urls;
    },
};
Plugins::OmniFlow::Plugin::_runGuarded($async_state, 'test async', sub { die "async boom" });
is($async_cb_calls, 1, 'runGuarded invokes callback once on async exception');
is($async_state->{finalized}, 1, 'runGuarded marks state finalized');
ok(ref $async_cb_urls eq 'ARRAY' && @$async_cb_urls == 0, 'runGuarded sends empty list on async exception');

# 7. _buildMusicIpMixUrl formats parameters and normalizes legacy rejectType
$main::PREFS{musicipHost} = '10.0.0.5';
$main::PREFS{musicipPort} = 10002;
$main::PREFS{lmsPathPrefix} = '/music';
$main::PREFS{musicipPathPrefix} = '/mnt/music';
my $mip_url = Plugins::OmniFlow::Plugin::_buildMusicIpMixUrl(
    $local, 4, 75, 10, 0,
    { style => 120, mixGenre => 1, rejectType => 'artist' }
);
ok(scalar($mip_url =~ m{^http://10\.0\.0\.5:10002/api/mix\?}), 'buildMusicIpMixUrl targets configured host/port');
ok(scalar($mip_url =~ /size=75&style=120&variety=4&mixgenre=1&rejectsize=10&rejecttype=tracks&content=text/), 'buildMusicIpMixUrl encodes normalized parameters');

# 8. _getProfiles fallback on invalid JSON (and full parsing when JSON::PP exists)
$main::PREFS{profilesJson} = '{bad json';
my $fallback_profiles = Plugins::OmniFlow::Plugin::_getProfiles();
is(scalar(@$fallback_profiles), 1, 'getProfiles falls back to legacy profile on invalid JSON');
is($fallback_profiles->[0]{mixSource}, 'musicip', 'legacy fallback defaults mixSource to musicip');
if (eval { require JSON::PP; 1 }) {
    $main::PREFS{profilesJson} = '[{"id":"Focus!","name":"Focus"},{"id":"focus","name":"Dup"},{"id":"chill","name":"Chill","mixSource":"bliss"}]';
    my $parsed_profiles = Plugins::OmniFlow::Plugin::_getProfiles();
    is(scalar(@$parsed_profiles), 2, 'getProfiles deduplicates sanitized profile IDs');
    is($parsed_profiles->[0]{id}, 'focus', 'getProfiles sanitizes profile ID');
    is($parsed_profiles->[1]{mixSource}, 'bliss', 'getProfiles preserves per-profile mixSource');
}

# 9. _batchFetchLibraryViewTrackIds with mocked dbh filters accurately
$main::USE_MOCK_DBH = 1;
$main::MOCK_LIBRARY_TRACKS{'lib_jazz'} = { 101 => 1, 103 => 1 };
my $view_set = Plugins::OmniFlow::Plugin::_batchFetchLibraryViewTrackIds('lib_jazz', [101, 102, 103]);
ok($view_set->{101} && !$view_set->{102} && $view_set->{103}, 'batchFetchLibraryViewTrackIds returns only tracks in view');

# 10. _evaluateCandidateTracks enforces rating, unrated, exclusions, duration, and repeatDays
$main::USE_MOCK_DBH = 1;
my $now = time();
my $t_good  = MockTrack->new(id => 201, url => 'file:///music/Jazz/good.flac',  title => 'Good Tune', artist => 'Miles Davis', album => 'Kind', secs => 240, genre => 'Jazz');
my $t_low   = MockTrack->new(id => 202, url => 'file:///music/Jazz/low.flac',   title => 'Low Tune',  artist => 'Other',       album => 'Low',  secs => 240, genre => 'Jazz');
my $t_unr   = MockTrack->new(id => 203, url => 'file:///music/Jazz/unr.flac',   title => 'Unrated',   artist => 'Other',       album => 'Unr',  secs => 240, genre => 'Jazz');
my $t_short = MockTrack->new(id => 204, url => 'file:///music/Jazz/short.flac', title => 'Intro',     artist => 'Other',       album => 'Sh',   secs => 45,  genre => 'Jazz');
my $t_genre = MockTrack->new(id => 205, url => 'file:///music/Xmas/x.flac',     title => 'Snow',      artist => 'Other',       album => 'X',    secs => 240, genre => 'Holiday');
my $t_comp  = MockTrack->new(id => 206, url => 'file:///music/Comp/c.flac',     title => 'Hit',       artist => 'Various',     album => 'Best', secs => 240, genre => 'Jazz', compilation => 1);
my $t_rec   = MockTrack->new(id => 207, url => 'file:///music/Jazz/rec.flac',   title => 'Recent',    artist => 'Fresh',       album => 'R',    secs => 240, genre => 'Jazz');
%main::MOCK_PERSISTENT = (
    $t_good->url  => { rating => 80, lastPlayed => $now - (30 * 86400) },
    $t_low->url   => { rating => 40, lastPlayed => $now - (30 * 86400) },
    $t_unr->url   => { rating => 0,  lastPlayed => 0 },
    $t_short->url => { rating => 90, lastPlayed => 0 },
    $t_genre->url => { rating => 90, lastPlayed => 0 },
    $t_comp->url  => { rating => 90, lastPlayed => 0 },
    $t_rec->url   => { rating => 90, lastPlayed => $now - 3600 },
);
my $eval_cb_urls;
my $eval_state = {
    client          => $client,
    cb              => sub { $eval_cb_urls = $_[1]; },
    finalized       => 0,
    libraryId       => '',
    wanted          => 5,
    unratedSlots    => 0,
    attempt         => 1,
    maxRetries      => 1,
    seeds           => [$local],
    selected        => [],
    fallbackUnrated => [],
    seenUrls        => {},
    triedSeeds      => {},
    tasteHits       => 0,
    tasteChecked    => 0,
    tasteCached     => 0,
    elapsedMs       => 0,
    profile         => {
        mixSource             => 'musicip',
        minRating             => 60,
        unratedMode           => 'exclude',
        trackRepeatDays       => 7,
        excludedGenres        => 'Holiday',
        excludedArtists       => '',
        excludedPathPatterns  => '',
        excludedTitleKeywords => '',
        excludeCompilations   => 1,
        minDurationSec        => 90,
        maxDurationSec        => 600,
        fallbackBehavior      => 'stop_strict',
    },
    skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, cooldown => 0 },
};
my @cands = map { { track => $_, lmsPath => $_->url, url => $_->url } } ($t_good, $t_low, $t_unr, $t_short, $t_genre, $t_comp, $t_rec);
Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($eval_state, $local, \@cands, 'MusicIP');
is(scalar(@{$eval_cb_urls || []}), 1, 'evaluateCandidateTracks accepts only track passing all filters');
is($eval_cb_urls->[0], $t_good->url, 'evaluateCandidateTracks keeps expected high-rated track');
is($eval_state->{skipStats}{ratingLow}, 1, 'skipStats tracks low-rated rejection');
is($eval_state->{skipStats}{unrated}, 1, 'skipStats tracks unrated rejection');
is($eval_state->{skipStats}{duration}, 1, 'skipStats tracks duration rejection');
is($eval_state->{skipStats}{repeatDays}, 1, 'skipStats tracks repeatDays rejection');
ok($eval_state->{skipStats}{excluded} >= 2, 'skipStats tracks genre and compilation exclusions');

# 11. _normalizeSongTitle and _buildSongVersionKey collapse versions while preserving parts and covers
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Heroes (2017 Remaster)'), 'heroes', 'strips remaster suffix');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Heroes - Live at Wembley'), 'heroes', 'strips live dash suffix');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Heroes (Acoustic) [Bonus Track]'), 'heroes', 'strips multiple version tags');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Heroes - Radio Edit'), 'heroes', 'strips radio edit suffix');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle("Heroes \x{2013} Live at Wembley"), 'heroes', 'strips en-dash live suffix');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle("Heroes \x{2014} Radio Edit"), 'heroes', 'strips em-dash radio edit suffix');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Heroes (feat. Someone)'), 'heroes', 'strips feat suffix');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle("(Don't Fear) The Reaper"), 'don t fear the reaper', 'preserves leading non-version parens');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Shine On You Crazy Diamond (Part I)'), 'shine on you crazy diamond part i', 'preserves Part I marker');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Shine On You Crazy Diamond (Part II)'), 'shine on you crazy diamond part ii', 'preserves Part II marker');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Song - Stay With Me'), 'song stay with me', 'preserves real subtitle containing with');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Song - Take Me Home'), 'song take me home', 'preserves real subtitle containing take');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Song - Original Sin'), 'song original sin', 'preserves real subtitle containing original');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Song - Radio Ga Ga'), 'song radio ga ga', 'preserves real subtitle containing radio');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Song - Cut the Rope'), 'song cut the rope', 'preserves real subtitle containing cut');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Song (Stay With Me)'), 'song stay with me', 'preserves paren subtitle containing with');
is(Plugins::OmniFlow::Plugin::_normalizeSongTitle('Song - Single Life'), 'song single life', 'preserves real subtitle containing single');
ok(
    Plugins::OmniFlow::Plugin::_buildSongVersionKey('David Bowie', 'Heroes (Remastered 2017)')
    eq Plugins::OmniFlow::Plugin::_buildSongVersionKey('David Bowie', 'Heroes - Live'),
    'same artist + different versions share one songVersionKey'
);
ok(
    Plugins::OmniFlow::Plugin::_buildSongVersionKey('David Bowie', 'Heroes')
    ne Plugins::OmniFlow::Plugin::_buildSongVersionKey('Peter Gabriel', 'Heroes'),
    'covers by different artists stay distinct'
);

# 12. dedupeSongVersions blocks duplicate versions in playlist AND within repeatDays window
$main::USE_MOCK_DBH = 1;
my $t_ver_recent = MockTrack->new(id => 301, url => 'file:///music/Alt/yesterday_orig.flac', title => 'Yesterday', artist => 'The Beatles', album => 'Help', secs => 125, genre => 'Rock');
my $t_ver_dup    = MockTrack->new(id => 302, url => 'file:///music/Alt/yesterday_live.flac', title => 'Yesterday - Live at Tokyo', artist => 'Beatles', album => 'Live', secs => 140, genre => 'Rock');
my $t_ver_seed   = MockTrack->new(id => 303, url => 'file:///music/Alt/blackbird_orig.flac', title => 'Blackbird', artist => 'The Beatles', album => 'White', secs => 140, genre => 'Rock');
my $t_ver_pldup  = MockTrack->new(id => 304, url => 'file:///music/Alt/blackbird_demo.flac', title => 'Blackbird (Demo)', artist => 'The Beatles', album => 'Anthology', secs => 140, genre => 'Rock');
my $t_ver_keep   = MockTrack->new(id => 305, url => 'file:///music/Alt/something.flac',      title => 'Something (2009 Remaster)', artist => 'The Beatles', album => 'Abbey', secs => 180, genre => 'Rock');
$main::TRACKS_BY_URL{$_->url} = $_ for ($t_ver_recent, $t_ver_dup, $t_ver_seed, $t_ver_pldup, $t_ver_keep);
%main::MOCK_PERSISTENT = (
    $t_ver_recent->url => { rating => 90, lastPlayed => $now - (2 * 86400) },
    $t_ver_dup->url    => { rating => 90, lastPlayed => 0 },
    $t_ver_seed->url   => { rating => 90, lastPlayed => 0 },
    $t_ver_pldup->url  => { rating => 90, lastPlayed => 0 },
    $t_ver_keep->url   => { rating => 90, lastPlayed => $now - (30 * 86400) },
);
my $dedupe_cb_urls;
my $dedupe_state = {
    client          => $client,
    cb              => sub { $dedupe_cb_urls = $_[1]; },
    finalized       => 0,
    libraryId       => '',
    wanted          => 5,
    unratedSlots    => 0,
    attempt         => 1,
    maxRetries      => 1,
    seeds           => [$t_ver_seed],
    selected        => [],
    fallbackUnrated => [],
    seenUrls        => {},
    triedSeeds      => {},
    tasteHits       => 0,
    tasteChecked    => 0,
    tasteCached     => 0,
    elapsedMs       => 0,
    profile         => {
        mixSource             => 'musicip',
        minRating             => 60,
        unratedMode           => 'exclude',
        trackRepeatDays       => 7,
        dedupeSongVersions    => 1,
        trackCooldown         => 0,
        artistCooldown        => 0,
        albumCooldown         => 0,
        excludedGenres        => '',
        excludedArtists       => '',
        excludedPathPatterns  => '',
        excludedTitleKeywords => '',
        excludeCompilations   => 0,
        minDurationSec        => 0,
        maxDurationSec        => 0,
        fallbackBehavior      => 'stop_strict',
    },
    skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, cooldown => 0 },
};
my @dedupe_cands = map { { track => $_, lmsPath => $_->url, url => $_->url } } ($t_ver_dup, $t_ver_pldup, $t_ver_keep);
Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($dedupe_state, $t_ver_seed, \@dedupe_cands, 'MusicIP');
is(scalar(@{$dedupe_cb_urls || []}), 1, 'dedupeSongVersions keeps only non-duplicate song');
is($dedupe_cb_urls->[0], $t_ver_keep->url, 'dedupeSongVersions accepts unique song version');
is($dedupe_state->{skipStats}{songVersion}, 2, 'dedupeSongVersions tracks both recent and playlist version skips under songVersion');
is($dedupe_state->{skipStats}{repeatDays}, 0, 'dedupeSongVersions does not inflate repeatDays counter');
is($dedupe_state->{skipStats}{cooldown}, 0, 'dedupeSongVersions does not inflate cooldown counter');

# 13. Test Profile dry-run builder (custom seed + frequent fallback + 50/30s cap + summary)
{
    local %main::MOCK_PERSISTENT = %main::MOCK_PERSISTENT;
    my @dr_pool;
    for my $i (1 .. 6) {
        my $t = MockTrack->new(
            id     => 400 + $i,
            url    => "file:///music/Test/track_$i.flac",
            title  => "DryTrack $i",
            artist => "DryArtist $i",
            album  => "DryAlbum $i",
            secs   => 200,
            genre  => 'Rock',
        );
        $main::TRACKS_BY_URL{$t->url} = $t;
        $main::MOCK_PERSISTENT{$t->url} = { rating => 85, lastPlayed => 0, playCount => (100 - $i) };
        push @dr_pool, $t;
    }
    my $dr_low = MockTrack->new(
        id => 499, url => 'file:///music/Test/low.flac', title => 'DryLow', artist => 'DryLowArtist', album => 'Low', secs => 200, genre => 'Rock'
    );
    $main::TRACKS_BY_URL{$dr_low->url} = $dr_low;
    $main::MOCK_PERSISTENT{$dr_low->url} = { rating => 20, lastPlayed => 0, playCount => 1 };

    # Mock MusicIP returning pool + low-rated track once per seed
    my $dr_calls = 0;
    no warnings 'redefine';
    local *Slim::Networking::SimpleAsyncHTTP::get = sub {
        my ($self, $url, %args) = @_;
        $dr_calls++;
        my $body = join("\n", map { my $p = $_->url; $p =~ s{^file://}{}; $p } ($dr_low, @dr_pool)) . "\n";
        $self->{mock_content} = $body;
        if ($self->{cb}) {
            $self->{cb}->($self);
        }
    };
    local *Slim::Networking::SimpleAsyncHTTP::content = sub {
        my $self = shift;
        return defined $self->{mock_content} ? $self->{mock_content} : '';
    };
    use warnings 'redefine';

    my $dr_prof = {
        id => 'test_prof', name => 'Test Prof', mixSource => 'musicip',
        minRating => 60, unratedMode => 'exclude', trackRepeatDays => 0,
        dedupeSongVersions => 0, trackCooldown => 0, artistCooldown => 0, albumCooldown => 0,
        excludedGenres => '', excludedArtists => '', excludedPathPatterns => '', excludedTitleKeywords => '',
        excludeCompilations => 0, minDurationSec => 0, maxDurationSec => 0,
        mixSize => 50, tracksToAdd => 2, style => 140, variety => 3, mixGenre => 0,
        rejectSize => 0, rejectType => 'tracks', maxRetries => 1, fallbackBehavior => 'retry_next_seed',
        tasteSource => 'off', tasteWeight => 0, tasteRange => 'year', libraryViewMode => 'all', libraryViewId => '',
    };

    my $jobId = Plugins::OmniFlow::Plugin::startProfileTestRun({
        profile           => $dr_prof,
        artist            => 'DryArtist 1',
        title             => 'DryTrack 1',
        targetCount       => 50,
        timeLimitSec      => 30,
        deterministicSeed => 1,
    });
    my $st = Plugins::OmniFlow::Plugin::getProfileTestStatus($jobId);
    is($st->{status}, 'done', 'dry-run test profile job finishes cleanly');
    is($st->{timeLimitSec}, 30, 'dry-run accepts explicit 30s time limit');
    is($st->{maxRounds}, 100, 'dry-run defaults maxRounds to 100');
    is($st->{seedOrigin}, 'custom', 'dry-run honors explicit artist/title seed');
    is($st->{seedTitle}, 'DryTrack 1', 'dry-run uses matched seed track');
    ok($st->{foundCount} >= 1, 'dry-run collects eligible tracks');
    ok(($st->{skipSummary}{ratingLow} || 0) >= 1, 'dry-run records ratingLow skips in summary');

    # Empty seed picks most frequently played track automatically
    my $autoId = Plugins::OmniFlow::Plugin::startProfileTestRun({
        profile           => $dr_prof,
        targetCount       => 50,
        deterministicSeed => 1,
    });
    my $autoSt = Plugins::OmniFlow::Plugin::getProfileTestStatus($autoId);
    is($autoSt->{status}, 'done', 'dry-run with empty seed finishes cleanly');
    is($autoSt->{timeLimitSec}, 60, 'dry-run defaults to 60s when timeLimitSec omitted');
    is($autoSt->{seedOrigin}, 'frequent', 'dry-run with empty seed picks frequent track');
    is($autoSt->{seedTitle}, 'DryTrack 1', 'dry-run picks highest playCount track deterministically');

    # Empty seed returns no_seed_match when query matches nothing
    my $missId = Plugins::OmniFlow::Plugin::startProfileTestRun({
        profile      => $dr_prof,
        artist       => 'NoSuchArtistXYZ',
        title        => 'NoSuchTrackXYZ',
        targetCount  => 50,
        timeLimitSec => 30,
    });
    my $missSt = Plugins::OmniFlow::Plugin::getProfileTestStatus($missId);
    is($missSt->{status}, 'error', 'dry-run reports error when explicit seed is missing');
    is($missSt->{error}, 'no_seed_match', 'dry-run error code is no_seed_match');

    # Ratio mode (1 unrated per 10 tracks) must NOT let unrated tracks fill all slots ahead of rated tracks
    my @ratio_pool;
    for my $i (1 .. 20) {
        my $t = MockTrack->new(
            id     => 500 + $i,
            url    => "file:///music/Ratio/rated_$i.flac",
            title  => "RatioRated $i",
            artist => "RatioRatedArtist $i",
            album  => "RatioRatedAlbum $i",
            secs   => 200,
            genre  => 'Rock',
        );
        $main::TRACKS_BY_URL{$t->url} = $t;
        $main::MOCK_PERSISTENT{$t->url} = { rating => 80, lastPlayed => 0, playCount => 50 };
        push @ratio_pool, $t;
    }
    my @ratio_unrated;
    for my $i (1 .. 15) {
        my $u = MockTrack->new(
            id     => 600 + $i,
            url    => "file:///music/Ratio/unrated_$i.flac",
            title  => "RatioUnrated $i",
            artist => "RatioUnratedArtist $i",
            album  => "RatioUnratedAlbum $i",
            secs   => 200,
            genre  => 'Rock',
        );
        $main::TRACKS_BY_URL{$u->url} = $u;
        $main::MOCK_PERSISTENT{$u->url} = { rating => 0, lastPlayed => 0, playCount => 5 };
        push @ratio_unrated, $u;
    }

    no warnings 'redefine';
    local *Slim::Networking::SimpleAsyncHTTP::get = sub {
        my ($self, $url, %args) = @_;
        my $body = join("\n", map { my $p = $_->url; $p =~ s{^file://}{}; $p } (@ratio_unrated, @ratio_pool)) . "\n";
        $self->{mock_content} = $body;
        $self->{cb}->($self) if $self->{cb};
    };
    use warnings 'redefine';

    my $ratio_prof = {
        %$dr_prof,
        unratedMode          => 'ratio',
        unratedRatioCount    => 1,
        unratedRatioInterval => 10,
    };
    my $ratioId = Plugins::OmniFlow::Plugin::startProfileTestRun({
        profile           => $ratio_prof,
        artist            => 'RatioRatedArtist 1',
        title             => 'RatioRated 1',
        targetCount       => 20,
        timeLimitSec      => 30,
        deterministicSeed => 1,
    });
    my $ratioSt = Plugins::OmniFlow::Plugin::getProfileTestStatus($ratioId);
    my $unratedFound = scalar grep { $_->{unrated} } @{$ratioSt->{tracks} || []};
    my $ratedFound   = scalar grep { !$_->{unrated} } @{$ratioSt->{tracks} || []};
    is($ratioSt->{status}, 'done', 'dry-run with ratio mode completes');
    ok($ratedFound >= 15, "dry-run ratio mode preserves rated tracks first (got rated=$ratedFound, unrated=$unratedFound)");
    ok($unratedFound <= 2, "dry-run ratio mode caps unrated tracks to 1-per-10 ratio (got $unratedFound)");

    # 14. v1.1.7 Library View modes ('fixed' & 'follow_player'), profileId fallback, POST-only/405/CSRF, Play Now, and watchdog cleanup
    my $lvClient = MockClient->new('cc:dd:ee:ff:00:11', 'Living Room');
    local @main::CLIENTS = ($lvClient);
    local %main::MOCK_CLIENT_LIBS = ('cc:dd:ee:ff:00:11' => 'lib_rock');
    local $main::MOCK_LIBRARY_TRACKS{'lib_fixed'} = { 501 => 1, 502 => 1 };
    local $main::MOCK_LIBRARY_TRACKS{'lib_rock'}  = { 501 => 1 };

    my $fixedLvJob = Plugins::OmniFlow::Plugin::startProfileTestRun({
        profile => { %$dr_prof, libraryViewMode => 'fixed', libraryViewId => 'lib_fixed' },
        artist  => 'RatioRatedArtist 1',
        title   => 'RatioRated 1',
    });
    my $fixedLvSt = Plugins::OmniFlow::Plugin::getProfileTestStatus($fixedLvJob);
    is($fixedLvSt->{status}, 'done', 'dry-run fixed Library View runs without undefined sub error');
    ok($fixedLvSt->{foundCount} >= 1, 'dry-run fixed Library View finds matching view tracks');

    my $followLvJob = Plugins::OmniFlow::Plugin::startProfileTestRun({
        profile => { %$dr_prof, libraryViewMode => 'follow_player' },
        client  => $lvClient,
        artist  => 'RatioRatedArtist 1',
        title   => 'RatioRated 1',
    });
    my $followLvSt = Plugins::OmniFlow::Plugin::getProfileTestStatus($followLvJob);
    is($followLvSt->{status}, 'done', 'dry-run follow_player Library View runs without undefined sub error');

    # _handleWebTestStart: GET rejected with 405, invalid profileJson falls back cleanly via _getProfiles()
    my $getRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebTestStart($lvClient, {}, undef, MockHttpConn->new('GET'), $getRes);
    is($getRes->code, 405, '_handleWebTestStart rejects non-POST GET with HTTP 405');

    local $main::PREFS{profilesJson} = '[{"id":"test_prof","name":"Test Prof","mixSource":"musicip","minRating":60,"unratedMode":"exclude","libraryViewMode":"all"}]';
    my $fbJson = Plugins::OmniFlow::Plugin::_handleWebTestStart(
        $lvClient,
        { profileJson => '{invalid', profileId => 'test_prof', artist => 'RatioRatedArtist 1', title => 'RatioRated 1' },
        undef,
        MockHttpConn->new('POST'),
        MockWebResponse->new
    );
    ok(ref $fbJson eq 'SCALAR' && $$fbJson =~ /"status":"done"/, '_handleWebTestStart falls back cleanly via _getProfiles when profileJson is invalid');

    # LIKE wildcard escaping in _findSeedTrackByQuery (% and _ treated as literals)
    ok(!Plugins::OmniFlow::Plugin::_findSeedTrackByQuery('%', '%'), 'LIKE wildcard queries do not match non-literal titles');

    # playProfileTestRun: queues playlist clear/play/add on target player and handles missing player/job
    @main::EXECUTED_COMMANDS = ();
    my ($fbJobId) = (ref $fbJson eq 'SCALAR' && $$fbJson =~ /"id":"([^"]+)"/) ? ($1) : ($followLvJob);
    my $playRes = Plugins::OmniFlow::Plugin::playProfileTestRun({ jobId => $fbJobId, player => $lvClient->id });
    is($playRes->{status}, 'ok', 'playProfileTestRun queues playlist successfully');
    is($playRes->{playerName}, 'Living Room', 'playProfileTestRun reports player display name');
    ok(@main::EXECUTED_COMMANDS >= 2 && $main::EXECUTED_COMMANDS[0]{cmd}[1] eq 'clear' && $main::EXECUTED_COMMANDS[1]{cmd}[1] eq 'play', 'playProfileTestRun sends playlist clear + play');

    my $missPlay = Plugins::OmniFlow::Plugin::playProfileTestRun({ jobId => 'nonexistent_job_999' });
    is($missPlay->{status}, 'not_found', 'playProfileTestRun returns not_found for unknown job');

    # N5-v1.1.7: playProfileTestRun refuses running/failed jobs without touching any player
    {
        no warnings 'redefine';
        local *Slim::Networking::SimpleAsyncHTTP::get = sub { return 1; };
        my $runningId = Plugins::OmniFlow::Plugin::startProfileTestRun({
            profile => $dr_prof,
            artist  => 'RatioRatedArtist 1',
            title   => 'RatioRated 1',
        });
        @main::EXECUTED_COMMANDS = ();
        my $rRun = Plugins::OmniFlow::Plugin::playProfileTestRun({ jobId => $runningId, player => $lvClient->id });
        is($rRun->{status}, 'error', 'playProfileTestRun rejects running job');
        is($rRun->{error}, 'not_ready', 'playProfileTestRun returns not_ready for running job');
        is(scalar(@main::EXECUTED_COMMANDS), 0, 'playProfileTestRun running guard executes zero player commands');
        Plugins::OmniFlow::Plugin::shutdownPlugin();
    }
    my $failedId = Plugins::OmniFlow::Plugin::startProfileTestRun({
        profile => $dr_prof,
        artist  => 'NoSuchArtistXYZ',
        title   => 'NoSuchTrackXYZ',
    });
    @main::EXECUTED_COMMANDS = ();
    my $rErr = Plugins::OmniFlow::Plugin::playProfileTestRun({ jobId => $failedId, player => $lvClient->id });
    is($rErr->{status}, 'error', 'playProfileTestRun rejects failed job');
    is($rErr->{error}, 'job_failed', 'playProfileTestRun returns job_failed for error job');
    is(scalar(@main::EXECUTED_COMMANDS), 0, 'playProfileTestRun error guard executes zero player commands');

    # N2-v1.1.7: invalid/empty player in _handleWebTestPlay returns no_player without wiping clients()[0]
    @main::EXECUTED_COMMANDS = ();
    my $noPlayerJson = Plugins::OmniFlow::Plugin::_handleWebTestPlay(
        $lvClient,
        { jobId => $fbJobId, player => '' },
        undef,
        MockHttpConn->new('POST'),
        MockWebResponse->new
    );
    ok(ref $noPlayerJson eq 'SCALAR' && $$noPlayerJson =~ /"error":"no_player"/, '_handleWebTestPlay returns no_player when player param is empty');
    is(scalar(@main::EXECUTED_COMMANDS), 0, '_handleWebTestPlay does not touch unrelated player when player param is empty');

    # N1-v1.1.7: _isNonPostHttpRequest detects GET on $response->request even when $httpClient has no request() method
    my $respReqGet = MockWebResponse->new(request => MockHttpReq->new('GET'));
    Plugins::OmniFlow::Plugin::_handleWebTestPlay($lvClient, { jobId => $fbJobId, player => $lvClient->id }, undef, bless({}, 'MockBareSocket'), $respReqGet);
    is($respReqGet->code, 405, '_handleWebTestPlay rejects GET via $response->request when socket has no request()');

    my $playGetRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebTestPlay($lvClient, { jobId => $fbJobId }, undef, MockHttpConn->new('GET'), $playGetRes);
    is($playGetRes->code, 405, '_handleWebTestPlay rejects non-POST GET with HTTP 405');

    # Slim::Web::Pages + CSRF protection wiring in WEBUI initPlugin
    {
        local $OmniFlow::TestMocks::MOCK_WEBUI = 1;
        local @main::PROTECTED_URIS = ();
        local %main::REGISTERED_PAGES = ();
        Plugins::OmniFlow::Plugin->initPlugin();
        ok(scalar(@main::PROTECTED_URIS) >= 3, 'initPlugin registers CSRF protection on all 3 test JSON endpoints');
        ok(scalar(keys %main::REGISTERED_PAGES) >= 3, 'initPlugin registers test JSON endpoints via Slim::Web::Pages');
    }

    # Global Hits / Popularity filter (v1.2.0): thresholds, Last.fm + ListenBrainz cache, prefer/only, cold-cache fail-open
    is(Plugins::OmniFlow::Plugin::_getPopularityThreshold('relaxed'), 35, 'popularity threshold relaxed=35');
    is(Plugins::OmniFlow::Plugin::_getPopularityThreshold('normal'), 60, 'popularity threshold normal=60');
    is(Plugins::OmniFlow::Plugin::_getPopularityThreshold('strict'), 80, 'popularity threshold strict=80');

    my $popCache = Slim::Utils::Cache->new('omniflow');
    my $hitTrack = MockTrack->new(id => 901, url => 'file:///music/Hit/Lovely.flac', title => 'Lovely Day', artist => 'Bill Withers', album => 'Menagerie', genre => 'Soul', secs => 254);
    my $lowHitTrack = MockTrack->new(id => 902, url => 'file:///music/Hit/LovelyLow.flac', title => 'Lovely Day (Alt)', artist => 'Bill Withers', album => 'Menagerie', genre => 'Soul', secs => 254);
    my $obscureTrack = MockTrack->new(id => 903, url => 'file:///music/Hit/Obscure.flac', title => 'Lobby Jam (Demo)', artist => 'Studio Quintet', album => 'Tape', genre => 'Jazz', secs => 210);
    $main::MOCK_PERSISTENT{$lowHitTrack->url} = { rating => 20 };
    $main::TRACKS{$hitTrack->url} = $hitTrack;
    $main::TRACKS{$lowHitTrack->url} = $lowHitTrack;
    $main::TRACKS{$obscureTrack->url} = $obscureTrack;

    # Cold cache: fail-open so first mix never deadlocks at 0 tracks
    local $main::PREFS{lastfmApiKey} = '';
    delete $popCache->{store}{lb_global_recordings_1000};
    delete $popCache->{store}{lb_global_artists_1000};
    my $coldRes = Plugins::OmniFlow::Plugin::_getTrackPopularityScore($obscureTrack, { popularitySource => 'auto' });
    is($coldRes->{hasAnyData}, 0, 'cold popularity cache reports hasAnyData=0');
    is($coldRes->{pending}, 1, 'cold popularity cache reports pending=1');

    # Seed ListenBrainz keyless sitewide cache + Last.fm artist top tracks cache
    $popCache->set('lb_global_recordings_1000', { 'bill withers::lovely day' => 95 });
    $popCache->set('lb_global_artists_1000', { 'bill withers' => 92 });
    local $main::PREFS{lastfmApiKey} = 'test_api_key_placeholder';
    $popCache->set('lfm_toptracks_bill withers', { 'lovely day' => 98 });
    $popCache->set('lfm_toptracks_studio quintet', {});

    my $popHitInfo = Plugins::OmniFlow::Plugin::_getTrackPopularityScore($hitTrack, { popularitySource => 'both' });
    ok($popHitInfo->{score} >= 90 && $popHitInfo->{source} eq 'Last.fm + ListenBrainz', 'combined Last.fm + ListenBrainz score ranks global hit highly');

    my $popObscInfo = Plugins::OmniFlow::Plugin::_getTrackPopularityScore($obscureTrack, { popularitySource => 'both' });
    is($popObscInfo->{score}, 0, 'cached obscure track scores 0');

    # Deezer Public API (keyless) rank normalization, extraction, auto rescue, and sequential queue
    is(Plugins::OmniFlow::Plugin::_normalizeDeezerRank(910000), 91, 'normalizeDeezerRank maps 910000 -> 91');
    is(Plugins::OmniFlow::Plugin::_normalizeDeezerRank(1500000), 100, 'normalizeDeezerRank clamps above 100');
    is(Plugins::OmniFlow::Plugin::_normalizeDeezerRank(-5), 0, 'normalizeDeezerRank rejects negative rank');

    my $dzParsed = Plugins::OmniFlow::Plugin::_extractDeezerTrackScore({
        data => [
            { title => 'Lovefool', rank => 420000, artist => { name => 'Cover Band' } },
            { title => 'Lovefool', rank => 650000, artist => { name => 'The Cardigans' } },
            { title => 'Lovefool (Radio Edit)', rank => 780000, artist => { name => 'The Cardigans' } },
        ],
    }, 'cardigans', 'lovefool');
    is($dzParsed->{score}, 78, 'extractDeezerTrackScore matches artist/title and keeps highest rank across editions');

    my $dzMiss = Plugins::OmniFlow::Plugin::_extractDeezerTrackScore({
        data => [{ title => 'Unrelated Song', rank => 900000, artist => { name => 'Other Artist' } }],
    }, 'cardigans', 'lovefool');
    is($dzMiss->{score}, 0, 'extractDeezerTrackScore returns 0 when no artist/title matches');

    my $rescueTrack = MockTrack->new(id => 904, url => 'file:///music/Hit/Lovefool.flac', title => 'Lovefool', artist => 'The Cardigans', album => 'First Band on the Moon', genre => 'Pop', secs => 199);
    local $main::PREFS{lastfmApiKey} = '';
    $popCache->set('lb_global_recordings_1000', { 'bill withers::lovely day' => 95, 'cardigans::lovefool' => 32 });
    $popCache->set('deezer_pop_cardigans::lovefool', { score => 78, rank => 780000 });
    my $dzOnly = Plugins::OmniFlow::Plugin::_getTrackPopularityScore($rescueTrack, { popularitySource => 'deezer' });
    is($dzOnly->{score}, 78, 'deezer source returns cached Deezer score');
    is($dzOnly->{source}, 'Deezer', 'deezer source labels Deezer');
    my $autoRescue = Plugins::OmniFlow::Plugin::_getTrackPopularityScore($rescueTrack, { popularitySource => 'auto' });
    is($autoRescue->{score}, 78, 'keyless auto mode rescues low ListenBrainz score (32) with Deezer (78)');
    is($autoRescue->{source}, 'Deezer', 'auto mode labels winning source only (no misleading blend)');
    local $main::PREFS{lastfmApiKey} = 'test_api_key_placeholder';

    {
        no warnings 'redefine';
        my $dzNow = 5000.0;
        my $dzCount = 0;
        my $dzLastTimerDelay = 0;
        my ($dzOkCb, $dzErrCb);
        local *MockDzRes::content = sub { return $_[0]->{_content}; };
        local *MockDzHttpErr::code = sub { return $_[0]->{_code}; };
        local *Time::HiRes::time = sub { $dzNow };
        local *Slim::Networking::SimpleAsyncHTTP::new = sub {
            my ($class, $okCb, $errCb) = @_;
            $dzOkCb  = $okCb;
            $dzErrCb = $errCb;
            return bless {}, $class;
        };
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            $dzCount++;
            return 1;
        };
        local *Slim::Utils::Timers::setTimer = sub {
            my ($obj, $when, $cb) = @_;
            $dzLastTimerDelay = $when - $dzNow;
            return 1;
        };

        my $dzQ1 = MockTrack->new(id => 905, url => 'file:///music/Hit/DzQ1.flac', title => 'Hit One', artist => 'Act Dz', album => 'A', genre => 'Pop', secs => 200);
        my $dzQ2 = MockTrack->new(id => 906, url => 'file:///music/Hit/DzQ2.flac', title => 'Hit Two', artist => 'Act Dz', album => 'A', genre => 'Pop', secs => 200);
        my $dzQ3 = MockTrack->new(id => 907, url => 'file:///music/Hit/DzQ3.flac', title => 'Hit Three', artist => 'Act Dz', album => 'A', genre => 'Pop', secs => 200);
        Plugins::OmniFlow::Plugin::_queueDeezerTrackPopularityFetch($dzQ1);
        Plugins::OmniFlow::Plugin::_queueDeezerTrackPopularityFetch($dzQ2);
        Plugins::OmniFlow::Plugin::_queueDeezerTrackPopularityFetch($dzQ3);
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 1, 'Deezer queue dispatches 1 request at a time');
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 1, 'Deezer queue does not overlap active HTTP requests');
        $dzOkCb->(bless { _content => '{"data":[{"title":"Hit One","rank":720000,"artist":{"name":"Act Dz"}}]}' }, 'MockDzRes');
        my $dzCached = $popCache->get('deezer_pop_act dz::hit one');
        is($dzCached->{score}, 72, 'Deezer callback caches normalized track score');
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 2, 'Deezer queue advances to next item after completion');
        $dzOkCb->(bless { _content => '{"data":[]}' }, 'MockDzRes');
        my $dzNeg = $popCache->get('deezer_pop_act dz::hit two');
        is($dzNeg->{score}, 0, 'Deezer callback negative-caches missing tracks as score 0');

        # N9: Deezer HTTP 429 response (3rd callback arg) triggers 10s backoff window
        my $dzQ4 = MockTrack->new(id => 908, url => 'file:///music/Hit/DzQ4.flac', title => 'Hit Four', artist => 'Act Dz', album => 'A', genre => 'Pop', secs => 200);
        Plugins::OmniFlow::Plugin::_queueDeezerTrackPopularityFetch($dzQ4);
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 3, 'Deezer queue dispatches 3rd item');
        $dzErrCb->(bless({ _code => undef }, 'MockDzHttpErr'), 'Too Many Requests', bless({ _code => 429 }, 'MockDzHttpErr'));
        ok($dzLastTimerDelay >= 9.9 && $dzLastTimerDelay <= 10.1, "Deezer HTTP 429 response->code schedules 10s backoff (got=$dzLastTimerDelay)");
        $dzNow += 2;
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 3, 'Deezer HTTP 429 backoff blocks queued 4th item during window');
        $dzNow += 11;
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 4, 'Deezer HTTP 429 queue dispatches 4th item after backoff expires');

        # N9c: Deezer HTTP 503 response (3rd callback arg, digitless error text) triggers 10s backoff
        my $dzQ5 = MockTrack->new(id => 909, url => 'file:///music/Hit/DzQ5.flac', title => 'Hit Five', artist => 'Act Dz', album => 'A', genre => 'Pop', secs => 200);
        Plugins::OmniFlow::Plugin::_queueDeezerTrackPopularityFetch($dzQ5);
        $dzErrCb->(bless({ _code => undef }, 'MockDzHttpErr'), 'Temporary upstream error', bless({ _code => 503 }, 'MockDzHttpErr'));
        ok($dzLastTimerDelay >= 9.9 && $dzLastTimerDelay <= 10.1, "Deezer HTTP 503 response->code schedules 10s backoff (got=$dzLastTimerDelay)");
        $dzNow += 2;
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 4, 'Deezer HTTP 503 backoff blocks queued 5th item during window');

        # N9d: Deezer HTTP 200 JSON error.code == 4 triggers 10s backoff
        $dzNow += 11;
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 5, 'Deezer HTTP 503 queue dispatches 5th item after backoff expires');
        my $dzQ6 = MockTrack->new(id => 910, url => 'file:///music/Hit/DzQ6.flac', title => 'Hit Six', artist => 'Act Dz', album => 'A', genre => 'Pop', secs => 200);
        Plugins::OmniFlow::Plugin::_queueDeezerTrackPopularityFetch($dzQ6);
        $dzOkCb->(bless { _content => '{"error":{"code":4,"message":"rate limit exceeded"}}' }, 'MockDzRes');
        ok($dzLastTimerDelay >= 9.9 && $dzLastTimerDelay <= 10.1, "Deezer HTTP 200 error.code 4 schedules 10s backoff (got=$dzLastTimerDelay)");
        $dzNow += 2;
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 5, 'Deezer HTTP 200 error.code 4 backoff blocks queued 6th item during window');
        $dzNow += 11;
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 6, 'Deezer HTTP 200 error.code 4 queue dispatches 6th item after backoff expires');

        # Do NOT negative-cache HTML error pages or transient JSON errors (e.g. "Service busy")
        my $dzQ7 = MockTrack->new(id => 911, url => 'file:///music/Hit/DzQ7.flac', title => 'Hit Seven', artist => 'Act Dz', album => 'A', genre => 'Pop', secs => 200);
        my $dzQ8 = MockTrack->new(id => 912, url => 'file:///music/Hit/DzQ8.flac', title => 'Hit Eight', artist => 'Act Dz', album => 'A', genre => 'Pop', secs => 200);
        $dzOkCb->(bless { _content => '<html>Service Unavailable</html>' }, 'MockDzRes');
        is($popCache->get('deezer_pop_act dz::hit six'), undef, 'Deezer HTML error page is NOT cached as score 0');
        Plugins::OmniFlow::Plugin::_queueDeezerTrackPopularityFetch($dzQ7);
        Plugins::OmniFlow::Plugin::_queueDeezerTrackPopularityFetch($dzQ8);
        $dzNow += 2;
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 7, 'Deezer queue advances after invalid HTML payload');
        $dzOkCb->(bless { _content => '{"error":{"code":500,"message":"Service busy"}}' }, 'MockDzRes');
        is($popCache->get('deezer_pop_act dz::hit seven'), undef, 'Deezer JSON error payload without data[] is NOT cached as score 0');
        $dzNow += 2;
        Plugins::OmniFlow::Plugin::_processDeezerPopQueue();
        is($dzCount, 8, 'Deezer queue advances after JSON error payload');
    }

    # N6: shutdownPlugin clears pending queues and kills timers
    {
        my $killed = 0;
        no warnings 'redefine';
        local *Slim::Utils::Timers::killTimers = sub { $killed++; return 1 };
        Plugins::OmniFlow::Plugin::shutdownPlugin();
        ok($killed >= 2, 'shutdownPlugin kills both MusicBrainz and Deezer queue timers');
    }

    # P0 regression (v1.2.1): LB warm + Deezer cold + source=auto must fail-open while Deezer is still pending
    local $main::PREFS{lastfmApiKey} = '';
    my $obscKey = Plugins::OmniFlow::Plugin::_buildSongVersionKey($obscureTrack->artistName, $obscureTrack->title);
    delete $popCache->{store}{"deezer_pop_${obscKey}"};
    my $warmLbColdDzState = {
        client => $lvClient,
        profile => {
            mixSource => 'musicip', minRating => 40, unratedMode => 'allow',
            trackRepeatDays => 0, dedupeSongVersions => 0, minDurationSec => 0, maxDurationSec => 0,
            artistCooldown => 0, albumCooldown => 0, trackCooldown => 0,
            tasteSource => 'off', tasteWeight => 0,
            popularityMode => 'only', popularityStrictness => 'strict', popularitySource => 'auto',
            libraryViewMode => 'all', libraryViewId => '',
        },
        libraryId => '', seeds => [$hitTrack], attempt => 0, maxRetries => 0, wanted => 5, unratedSlots => 0,
        selected => [], fallbackUnrated => [], seenUrls => {},
        skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 },
    };
    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks(
        $warmLbColdDzState, $obscureTrack,
        [{ lmsPath => '/music/Hit/Obscure.flac', url => $obscureTrack->url, track => $obscureTrack }],
        'MusicIP'
    );
    is($warmLbColdDzState->{skipStats}{notPopular}, 0, 'P0: Hits only fails open when LB is warm but Deezer lookup is still pending');
    is(scalar(@{$warmLbColdDzState->{selected}}), 1, 'P0: keeps uncached track during Deezer warmup');
    Plugins::OmniFlow::Plugin::shutdownPlugin();
    local $main::PREFS{lastfmApiKey} = 'test_api_key_placeholder';

    # v1.2.2 regression: Last.fm api_key must be sent via POST body (never URL) & redacted in logs, plus _runGuarded on taste callbacks
    {
        local $main::PREFS{tasteSource} = 'lastfm';
        local $main::PREFS{lastfmUsername} = 'lfm_test_user';
        local $main::PREFS{lastfmApiKey} = 'SUPER_SECRET_LFM_KEY_123';
        local $main::LAST_HTTP_GET_URL = undef;
        local $main::LAST_HTTP_POST = undef;
        local $main::NEXT_HTTP_BODY = '{"topartists":{"artist":[{"name":"Miles Davis","playcount":"42"}]}}';
        delete $popCache->{store}{'lfm_artists_lfm_test_user_year_250'};

        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'lastfm', tasteRange => 'year' });
        ok(!defined $main::LAST_HTTP_GET_URL, 'Last.fm taste refresh does not send HTTP GET with api_key in URL');
        ok(defined $main::LAST_HTTP_POST && $main::LAST_HTTP_POST->{url} eq 'https://ws.audioscrobbler.com/2.0/', 'Last.fm taste refresh POSTs to clean 2.0 endpoint');
        ok(defined $main::LAST_HTTP_POST && ($main::LAST_HTTP_POST->{body} || '') =~ /api_key=SUPER_SECRET_LFM_KEY_123/, 'Last.fm taste refresh sends api_key inside POST form body');

        delete $popCache->{store}{'lfm_toptracks_bill withers'};
        local $main::LAST_HTTP_POST = undef;
        local $main::NEXT_HTTP_BODY = '{"toptracks":{"track":[{"name":"Lovely Day"}]}}';
        Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Bill Withers');
        ok(defined $main::LAST_HTTP_POST && ($main::LAST_HTTP_POST->{body} || '') =~ /method=artist\.gettoptracks.*api_key=SUPER_SECRET_LFM_KEY_123/, 'Last.fm artist.gettoptracks sends api_key inside POST form body');

        # _redactSecrets strips api_key from logged error messages & _runGuarded catches taste callback crash
        is(Plugins::OmniFlow::Plugin::_redactSecrets('HTTP failed https://ws.audioscrobbler.com/2.0/?api_key=SECRET99&format=json'), 'HTTP failed https://ws.audioscrobbler.com/2.0/?api_key=[REDACTED]&format=json', '_redactSecrets redacts api_key from error text');
        delete $popCache->{store}{'lfm_artists_lfm_test_user_year_250'};
        local $main::NEXT_HTTP_BODY = 'bad';
        my $crashCaught = eval {
            no warnings 'redefine';
            local *Plugins::OmniFlow::Plugin::from_json = sub { die "taste boom api_key=SECRET_BOOM_42" };
            Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'lastfm', tasteRange => 'year' });
            1;
        };
        ok($crashCaught, '_refreshTasteCacheIfNeeded wraps callbacks in _runGuarded so JSON/callback errors do not escape');

        # Last.fm artist.gettoptracks must skip caching on HTML or transient error!=6, but cache empty on error==6 ("artist not found")
        delete $popCache->{store}{'lfm_toptracks_err html artist'};
        local $main::NEXT_HTTP_BODY = '<html><body>Bad Gateway</body></html>';
        Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Err Html Artist');
        is($popCache->get('lfm_toptracks_err html artist'), undef, 'Last.fm top tracks skips cache on HTML / malformed JSON');

        delete $popCache->{store}{'lfm_toptracks_err rate artist'};
        local $main::NEXT_HTTP_BODY = '{"error":29,"message":"Rate limit exceeded"}';
        Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Err Rate Artist');
        is($popCache->get('lfm_toptracks_err rate artist'), undef, 'Last.fm top tracks skips cache on transient API error (error=29)');

        delete $popCache->{store}{'lfm_toptracks_missing obscure artist'};
        local $main::NEXT_HTTP_BODY = '{"error":6,"message":"The artist you supplied could not be found"}';
        Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Missing Obscure Artist');
        ok(ref($popCache->get('lfm_toptracks_missing obscure artist')) eq 'HASH', 'Last.fm top tracks caches empty map on error=6 (artist not found)');

        # Transient error (error=29) must keep popularityFetchInFlight active for 120s backoff
        local $main::LAST_HTTP_POST = undef;
        is(Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Err Rate Artist'), 0, 'Last.fm transient error keeps 120s in-flight cooldown before retry');
        ok(!defined $main::LAST_HTTP_POST, 'Last.fm transient error does not immediately re-POST during cooldown');

        # Rejected API key (error=10, error=26, or HTTP 403) disables Last.fm until key changes
        local $main::PREFS{lastfmApiKey} = 'BAD_LFM_KEY_10';
        local $main::NEXT_HTTP_BODY = '{"error":10,"message":"Invalid API key"}';
        delete $popCache->{store}{'lfm_toptracks_bad key act'};
        is(Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Bad Key Act'), 1, 'Last.fm initial request with bad key dispatches once');
        is(Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Another Bad Key Act'), 0, 'Last.fm error=10 remembers rejected key and skips further requests');
        my $badKeyTrack = MockTrack->new(id => 918, url => 'file:///music/Hit/BadKey.flac', title => 'Some Track', artist => 'Another Bad Key Act', album => 'A', genre => 'Pop', secs => 200);
        my $badKeyPop = Plugins::OmniFlow::Plugin::_getTrackPopularityScore($badKeyTrack, { popularitySource => 'both' });
        is($badKeyPop->{needLastFm}, 0, 'Last.fm error=10 stops _getTrackPopularityScore from requesting Last.fm');
        is($badKeyPop->{pending}, 0, 'Last.fm error=10 clears pending flag so Hits only stays active via other sources');

        # Changing the API key immediately re-enables Last.fm lookups
        local $main::PREFS{lastfmApiKey} = 'NEW_HTTP_403_KEY';
        local $main::NEXT_HTTP_ERROR = '403 Forbidden';
        is(Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Key 403 Act'), 1, 'Last.fm retries automatically after API key changes');
        is(Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Key 403 Act 2'), 0, 'Last.fm HTTP 403 remembers rejected key and skips further requests');

        # onSettingsSaved resets $lastfmBadKey so re-activated key can be tried again
        Plugins::OmniFlow::Plugin::onSettingsSaved();
        local $main::NEXT_HTTP_BODY = '{"toptracks":{"track":[{"name":"Recovered"}]}}';
        is(Plugins::OmniFlow::Plugin::_queueLastFmArtistPopularityFetch('Key Recovered Act'), 1, 'onSettingsSaved resets rejected Last.fm API key state');
        Plugins::OmniFlow::Plugin::shutdownPlugin();
    }

    # v1.2.2 regression (B2): _runGuarded clears registered state timers on exception
    {
        @main::TIMERS = ();
        my $timerSub = sub {};
        my $errState = {
            client => $lvClient,
            cb => sub {},
            finalized => 0,
        };
        Plugins::OmniFlow::Plugin::_registerStateTimer($errState, $errState, $timerSub);
        Slim::Utils::Timers::setTimer($errState, time() + 10, $timerSub);
        is(scalar(@main::TIMERS), 1, 'B2 precondition: active state timer registered');
        Plugins::OmniFlow::Plugin::_runGuarded($errState, 'B2 timer cleanup test', sub { die "boom" });
        is(scalar(@main::TIMERS), 0, 'B2: _runGuarded clears active state timers on exception');
    }

    # v1.2.2 regression (N3): fallbackUnrated keeps pure acoustic rank (no double-taste) and honors prefer popularity
    {
        my $popUnr1 = MockTrack->new(id => 951, url => 'file:///music/FB/U1.flac', title => 'Hit Unrated', artist => 'Bill Withers', album => 'A', genre => 'Soul', secs => 200);
        my $popUnr2 = MockTrack->new(id => 952, url => 'file:///music/FB/U2.flac', title => 'Deep Unrated', artist => 'Studio Quintet', album => 'B', genre => 'Soul', secs => 200);
        $main::TRACKS_BY_URL{$popUnr1->url} = $popUnr1;
        $main::TRACKS_BY_URL{$popUnr2->url} = $popUnr2;
        $main::MOCK_PERSISTENT{$popUnr1->url} = { rating => 0 };
        $main::MOCK_PERSISTENT{$popUnr2->url} = { rating => 0 };
        $popCache->set('lb_global_recordings_1000', { 'bill withers::lovely day' => 95, 'bill withers::hit unrated' => 95 });
        $popCache->set('lb_artists_test_lb_year_500', { 'studio quintet' => 100 });
        local $main::PREFS{listenbrainzUsername} = 'test_lb';

        my $fbOut = [];
        my $fbState = {
            client => $lvClient,
            cb => sub { $fbOut = $_[1] || []; },
            finalized => 0,
            profile => {
                mixSource => 'musicip', minRating => 60, unratedMode => 'ratio',
                unratedRatioCount => 1, unratedRatioInterval => 10,
                fallbackBehavior => 'retry_next_seed',
                tasteSource => 'listenbrainz', tasteWeight => 80, tasteRange => 'year',
                popularityMode => 'prefer', popularitySource => 'listenbrainz',
                trackRepeatDays => 0, dedupeSongVersions => 0, minDurationSec => 0, maxDurationSec => 0,
                artistCooldown => 0, albumCooldown => 0, trackCooldown => 0,
                libraryViewMode => 'all', libraryViewId => '',
            },
            libraryId => '', seeds => [$hitTrack], attempt => 1, maxRetries => 1,
            wanted => 1, unratedSlots => 0, selected => [], fallbackUnrated => [], seenUrls => {},
            skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 },
        };
        # U1 starts rank #0 (pure acoustic=100, pop=95), U2 starts rank #1 (pure acoustic=70, taste=100)
        Plugins::OmniFlow::Plugin::_evaluateCandidateTracks(
            $fbState, $hitTrack,
            [
                { lmsPath => '/music/FB/U1.flac', url => $popUnr1->url, track => $popUnr1 },
                { lmsPath => '/music/FB/U2.flac', url => $popUnr2->url, track => $popUnr2 },
            ],
            'MusicIP'
        );
        my ($u1Entry) = grep { $_->{track}->url eq $popUnr1->url } @{$fbState->{fallbackUnrated}};
        ok($u1Entry && $u1Entry->{acoustic} == 100 && $u1Entry->{pop} == 95, 'N3: fallbackUnrated preserves pure acoustic=100 and pop=95 regardless of hybrid sort');
        is(scalar(@$fbOut), 1, 'N3: fallbackUnrated selects one unrated track instead of dropping to Nummermix');
    }

    # v1.2.2 regression (N5 / N3-rest): dryRun per-batch unratedSlots does NOT accumulate debt across empty-unrated rounds
    {
        no warnings 'redefine';
        my @debtExtraRated;
        for my $ei (19 .. 22) {
            my $et = MockTrack->new(
                id => 550 + $ei, url => "file:///music/Ratio/rated_$ei.flac",
                title => "RatioRated $ei", artist => "RatioRatedArtist $ei",
                album => "RatioRatedAlbum $ei", secs => 200, genre => 'Rock',
            );
            $main::TRACKS_BY_URL{$et->url} = $et;
            $main::MOCK_PERSISTENT{$et->url} = { rating => 80, lastPlayed => 0, playCount => 50 };
            push @debtExtraRated, $et;
        }
        my $roundIdx = 0;
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            my ($self) = @_;
            $roundIdx++;
            # Round 1 returns 10 non-seed rated tracks (baseCount becomes 10 on Round 2).
            # Round 2 returns 10 unrated + 12 non-seed rated tracks; per-batch parity allows only 1 unrated slot (not 2!).
            my @list = $roundIdx == 1
                ? (@ratio_pool[1..10])
                : (@ratio_unrated[0..9], @ratio_pool[11..17], @debtExtraRated);
            $self->{mock_content} = join("\n", map { my $p = $_->url; $p =~ s{^file://}{}; $p } @list) . "\n";
            $self->{cb}->($self) if $self->{cb};
        };
        my $debtJob = Plugins::OmniFlow::Plugin::startProfileTestRun({
            profile => {
                %$dr_prof,
                tracksToAdd          => 10,
                unratedMode          => 'ratio',
                unratedRatioCount    => 1,
                unratedRatioInterval => 10,
            },
            artist            => 'RatioRatedArtist 1',
            title             => 'RatioRated 1',
            targetCount       => 20,
            deterministicSeed => 1,
        });
        my $debtSt = Plugins::OmniFlow::Plugin::getProfileTestStatus($debtJob);
        my $debtUnrated = scalar grep { $_->{unrated} } @{$debtSt->{tracks} || []};
        is($debtUnrated, 1, "N5: dryRun matches per-batch modulo (1 unrated in round 2 instead of accumulating debt, got=$debtUnrated)");
    }

    # Now negative-cache Deezer miss -> pending=0 -> only mode filters obscure track and keeps hit
    $popCache->set("deezer_pop_${obscKey}", { score => 0, rank => 0 });
    my $popState = {
        client => $lvClient,
        profile => {
            mixSource => 'musicip', minRating => 20, unratedMode => 'allow',
            trackRepeatDays => 0, dedupeSongVersions => 0, minDurationSec => 0, maxDurationSec => 0,
            artistCooldown => 0, albumCooldown => 0, trackCooldown => 0,
            tasteSource => 'off', tasteWeight => 0,
            popularityMode => 'only', popularityStrictness => 'strict', popularitySource => 'auto',
            libraryViewMode => 'all', libraryViewId => '',
        },
        libraryId => '',
        seeds => [$hitTrack],
        attempt => 0,
        maxRetries => 0,
        wanted => 5,
        unratedSlots => 0,
        selected => [],
        fallbackUnrated => [],
        seenUrls => {},
        skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 },
    };
    $popState->{profile}{minRating} = 40;
    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks(
        $popState,
        $obscureTrack,
        [
            { lmsPath => '/music/Hit/Lovely.flac', url => $hitTrack->url, track => $hitTrack },
            { lmsPath => '/music/Hit/LovelyLow.flac', url => $lowHitTrack->url, track => $lowHitTrack },
            { lmsPath => '/music/Hit/Obscure.flac', url => $obscureTrack->url, track => $obscureTrack },
        ],
        'MusicIP'
    );
    is(scalar(@{$popState->{selected}}), 1, 'Hits only keeps the global hit track');
    is($popState->{selected}[0]->url, $hitTrack->url, 'Hits only selected Lovely Day');
    is($popState->{skipStats}{notPopular}, 1, 'Hits only counts obscure track under skipStats.notPopular');
    is($popState->{skipStats}{ratingLow}, 1, 'Hits only still blocks low local rating (20 < 40)');

    # Year & decade filter (v1.2.1): range bounds, swapped bounds, and unknownYearMode allow/exclude
    my $yr70s = MockTrack->new(id => 911, url => 'file:///music/Yr/70s.flac', title => 'Classic 78', artist => 'Artist A', album => 'A', genre => 'Rock', secs => 220, year => 1978);
    my $yr80s = MockTrack->new(id => 912, url => 'file:///music/Yr/80s.flac', title => 'Neon 84', artist => 'Artist B', album => 'B', genre => 'Pop', secs => 220, year => 1984);
    my $yr90s = MockTrack->new(id => 913, url => 'file:///music/Yr/90s.flac', title => 'Grunge 93', artist => 'Artist C', album => 'C', genre => 'Rock', secs => 220, year => 1993);
    my $yrUnk = MockTrack->new(id => 914, url => 'file:///music/Yr/Unk.flac', title => 'Unknown Yr', artist => 'Artist D', album => 'D', genre => 'Pop', secs => 220, year => 0);
    $main::MOCK_PERSISTENT{$yr70s->url} = { rating => 80 };
    $main::MOCK_PERSISTENT{$yr80s->url} = { rating => 80 };
    $main::MOCK_PERSISTENT{$yr90s->url} = { rating => 80 };
    $main::MOCK_PERSISTENT{$yrUnk->url} = { rating => 80 };
    $main::TRACKS{$_->url} = $_ for ($yr70s, $yr80s, $yr90s, $yrUnk);

    my $yrStateExcl = {
        client => $lvClient,
        profile => {
            mixSource => 'musicip', minRating => 60, unratedMode => 'exclude',
            trackRepeatDays => 0, dedupeSongVersions => 0, minDurationSec => 0, maxDurationSec => 0,
            minYear => 1989, maxYear => 1980, unknownYearMode => 'exclude', yearSource => 'tag',
            artistCooldown => 0, albumCooldown => 0, trackCooldown => 0,
            tasteSource => 'off', tasteWeight => 0, popularityMode => 'off',
            libraryViewMode => 'all', libraryViewId => '',
        },
        libraryId => '', seeds => [$yr80s], attempt => 0, maxRetries => 0, wanted => 5, unratedSlots => 0,
        selected => [], fallbackUnrated => [], seenUrls => {},
        skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 },
    };
    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks(
        $yrStateExcl, $yr80s,
        [ map { { lmsPath => '/music/Yr/' . $_->id . '.flac', url => $_->url, track => $_ } } ($yr70s, $yr80s, $yr90s, $yrUnk) ],
        'MusicIP'
    );
    is(scalar(@{$yrStateExcl->{selected}}), 1, '80s year filter with swapped bounds + unknownYear=exclude keeps only 1984 track');
    is($yrStateExcl->{selected}[0]->url, $yr80s->url, '80s year filter selected Neon 84');
    is($yrStateExcl->{skipStats}{year}, 3, '80s year filter counts 1978, 1993, and missing year under skipStats.year');

    my $yrStateAllow = {
        client => $lvClient,
        profile => {
            mixSource => 'musicip', minRating => 60, unratedMode => 'exclude',
            trackRepeatDays => 0, dedupeSongVersions => 0, minDurationSec => 0, maxDurationSec => 0,
            minYear => 1980, maxYear => 1989, unknownYearMode => 'allow', yearSource => 'tag',
            artistCooldown => 0, albumCooldown => 0, trackCooldown => 0,
            tasteSource => 'off', tasteWeight => 0, popularityMode => 'off',
            libraryViewMode => 'all', libraryViewId => '',
        },
        libraryId => '', seeds => [$yr80s], attempt => 0, maxRetries => 0, wanted => 5, unratedSlots => 0,
        selected => [], fallbackUnrated => [], seenUrls => {},
        skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 },
    };
    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks(
        $yrStateAllow, $yr80s,
        [ map { { lmsPath => '/music/Yr/' . $_->id . '.flac', url => $_->url, track => $_ } } ($yr70s, $yr80s, $yr90s, $yrUnk) ],
        'MusicIP'
    );
    is(scalar(@{$yrStateAllow->{selected}}), 2, '80s year filter with unknownYear=allow keeps 1984 and missing-year track');
    is($yrStateAllow->{skipStats}{year}, 2, '80s year filter with unknownYear=allow skips only 1978 and 1993');

    # MusicBrainz year extraction & yearSource resolution (v1.2.0)
    is(
        Plugins::OmniFlow::Plugin::_extractEarliestYearFromMusicBrainz({ 'first-release-date' => '1969-05-12' }),
        1969,
        'extracts first-release-date year from MusicBrainz recording'
    );
    is(
        Plugins::OmniFlow::Plugin::_extractEarliestYearFromMusicBrainz({
            recordings => [
                { 'first-release-date' => '2018-01-01', releases => [{ date => '1984-06-15' }] },
                { 'first-release-date' => '1982-09-03' },
            ],
        }),
        1982,
        'extracts earliest year across MusicBrainz search recordings and releases'
    );

    my $mbRemaster = MockTrack->new(id => 921, url => 'file:///music/Yr/Remaster.flac', title => 'Neon Remaster', artist => 'Synth Band', album => 'Deluxe', genre => 'Pop', secs => 210, year => 2019);
    my $mbMissing  = MockTrack->new(id => 922, url => 'file:///music/Yr/NoTag.flac', title => 'Lost Track', artist => 'Mystery Act', album => 'Single', genre => 'Pop', secs => 200, year => 0);
    my $mbRemKey   = Plugins::OmniFlow::Plugin::_getMusicBrainzYearCacheKey($mbRemaster);
    my $mbMisKey   = Plugins::OmniFlow::Plugin::_getMusicBrainzYearCacheKey($mbMissing);
    $popCache->set($mbRemKey, { year => 1984 });

    my $rTag = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($mbRemaster, { yearSource => 'tag' });
    is($rTag->{year}, 2019, 'yearSource=tag uses local LMS tag (2019)');
    my $rMbFirst = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($mbRemaster, { yearSource => 'musicbrainz_first' });
    is($rMbFirst->{year}, 1984, 'yearSource=musicbrainz_first overrides remaster tag with cached 1984');
    is($rMbFirst->{source}, 'musicbrainz', 'yearSource=musicbrainz_first reports musicbrainz source');

    $popCache->set($mbMisKey, { year => 1986 });
    my $rFallback = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($mbMissing, { yearSource => 'tag_then_musicbrainz' });
    is($rFallback->{year}, 1986, 'yearSource=tag_then_musicbrainz fills missing tag from MusicBrainz cache');

    my $mbCold = MockTrack->new(id => 923, url => 'file:///music/Yr/Cold.flac', title => 'Cold Track', artist => 'Fresh Act', album => 'LP', genre => 'Pop', secs => 200, year => 0);
    my $rCold = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($mbCold, { yearSource => 'tag_then_musicbrainz' });
    is($rCold->{pending}, 1, 'cold missing-tag MusicBrainz lookup sets pending=1 (fail-open)');

    # Negative cache ({ year => 0 }) clears pending=0 so unknownYearMode=exclude applies
    my $mbNeg = MockTrack->new(id => 924, url => 'file:///music/Yr/Neg.flac', title => 'Neg Track', artist => 'No Match Act', album => 'Demo', genre => 'Pop', secs => 200, year => 0);
    my $mbNegKey = Plugins::OmniFlow::Plugin::_getMusicBrainzYearCacheKey($mbNeg);
    $popCache->set($mbNegKey, { year => 0 });
    my $rNeg = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($mbNeg, { yearSource => 'tag_then_musicbrainz' });
    is($rNeg->{year}, 0, 'negative-cached MusicBrainz lookup returns year=0');
    is($rNeg->{pending}, 0, 'negative-cached MusicBrainz lookup clears pending=0');

    # Wide Unicode cache-key regression: DbCache.pm dies on wide chars > 0xFF unless ASCII-encoded
    my $wideArtist = 'Anton' . chr(0x00ED) . 'n Dvo' . chr(0x0159) . chr(0x00E1) . 'k';
    my $wideTitle  = 'Ain' . chr(0x2019) . 't No Sunshine ' . chr(0x2014) . ' ' . chr(0x68B6);
    my $wideTrack  = MockTrack->new(id => 925, url => 'file:///music/Wide/01.flac', title => $wideTitle, artist => $wideArtist, album => 'Live', genre => 'Classical', secs => 240, year => 2020);
    $main::MOCK_PERSISTENT{$wideTrack->url} = { rating => 80 };
    $main::TRACKS{$wideTrack->url} = $wideTrack;
    my $safeWideKey = Plugins::OmniFlow::Plugin::_safeCacheKey("deezer_pop_${wideArtist}::${wideTitle}");
    ok(!utf8::is_utf8($safeWideKey) && $safeWideKey !~ /[^\x00-\x7F]/, '_safeCacheKey converts wide Unicode strings to pure ASCII octets');
    Plugins::OmniFlow::Plugin::_cacheSet("deezer_pop_" . Plugins::OmniFlow::Plugin::_buildSongVersionKey($wideArtist, $wideTitle), { score => 82, rank => 820000 }, 86400);
    my $widePopOk = eval {
        my $pRes = Plugins::OmniFlow::Plugin::_getTrackPopularityScore($wideTrack, { popularitySource => 'deezer', popularityMode => 'only' });
        is($pRes->{score}, 82, 'wide Unicode track retrieves Deezer popularity cache without DbCache error');
        my $yRes = Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear($wideTrack, { yearSource => 'musicbrainz_first' }, 1);
        is($yRes->{year}, 2020, 'wide Unicode track resolves MusicBrainz cache lookup without DbCache error');
        1;
    };
    ok($widePopOk, 'wide Unicode track/artist metadata never throws DbCache Wide character error');

    # MusicBrainz exponential backoff helper & sequential 503 retry handling
    is(Plugins::OmniFlow::Plugin::_computeMusicBrainzBackoff(0),  5,  'backoff starts at 5s');
    is(Plugins::OmniFlow::Plugin::_computeMusicBrainzBackoff(5),  10, 'backoff doubles 5s -> 10s');
    is(Plugins::OmniFlow::Plugin::_computeMusicBrainzBackoff(10), 20, 'backoff doubles 10s -> 20s');
    is(Plugins::OmniFlow::Plugin::_computeMusicBrainzBackoff(40), 60, 'backoff caps at 60s');
    is(Plugins::OmniFlow::Plugin::_computeMusicBrainzBackoff(60), 60, 'backoff stays capped at 60s');

    # Simulate strict sequential queue: second request must not fire while first is in flight
    my $fakeNow = 10_000;
    my $mbSeqCount = 0;
    my $mbLastErrCb;
    my $mbLastOkCb;
    my $mbLastTimerDelay = 0;
    my $fakeRes = bless { _content => '{"first-release-date":"1985-04-01"}' }, 'MockMbRes';
    sub MockMbRes::content { return $_[0]->{_content}; }
    {
        no warnings 'redefine';
        local *Time::HiRes::time = sub { return $fakeNow; };
        local *Slim::Networking::SimpleAsyncHTTP::new = sub {
            my ($class, $okCb, $errCb) = @_;
            $mbLastOkCb  = $okCb;
            $mbLastErrCb = $errCb;
            return bless {}, $class;
        };
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            $mbSeqCount++;
            return 1;
        };
        local *Slim::Utils::Timers::setTimer = sub {
            my ($obj, $when, $cb) = @_;
            $mbLastTimerDelay = $when - $fakeNow;
            return 1;
        };

        # Drain any item queued by earlier cold-cache test (e.g. mbCold)
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        while ($mbSeqCount > 0) {
            $mbSeqCount = 0;
            $mbLastOkCb->($fakeRes);
            $fakeNow += 2;
            Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        }

        my $mbQ1 = MockTrack->new(id => 931, url => 'file:///music/Yr/Q1.flac', title => 'Queue One', artist => 'Act A', album => 'A', genre => 'Pop', secs => 200, year => 0);
        my $mbQ2 = MockTrack->new(id => 932, url => 'file:///music/Yr/Q2.flac', title => 'Queue Two', artist => 'Act B', album => 'B', genre => 'Pop', secs => 200, year => 0);
        Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($mbQ1);
        Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($mbQ2);
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        is($mbSeqCount, 1, 'queue dispatches exactly 1 HTTP request');

        # Calling process again while request is active must NOT overlap
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        is($mbSeqCount, 1, 'queue refuses to overlap while HTTP request is active');

        # Simulate 503 response purely via 3rd callback arg (digitless error text) -> triggers 5s backoff and re-queues item
        {
            no warnings 'once';
            local *MockMbErrHttp::code = sub { return undef; };
            local *MockMbErrRes::code  = sub { return $_[0]->{_code}; };
            $mbLastErrCb->(bless({}, 'MockMbErrHttp'), 'Temporary upstream error', bless({ _code => 503 }, 'MockMbErrRes'));
        }
        ok($mbLastTimerDelay >= 4.9 && $mbLastTimerDelay <= 5.1, "503 triggers 5s backoff (got=$mbLastTimerDelay)");

        # Attempting to run before backoff expires must NOT dispatch
        $fakeNow += 2;
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        is($mbSeqCount, 1, 'queue respects active 503 backoff window');

        # Advancing past 5s backoff dispatches next item
        $fakeNow += 4;
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        is($mbSeqCount, 2, 'queue dispatches next item after backoff expires');

        # HTTP 200 success resets backoff to normal 3.5s spacing
        $mbLastOkCb->($fakeRes);
        ok($mbLastTimerDelay >= 3.4 && $mbLastTimerDelay <= 3.6, "success resets spacing to 3.5s (got=$mbLastTimerDelay)");

        # Drain re-queued $mbQ1 left at the front of @musicbrainzYearQueue from the 503 test above
        $fakeNow += 4;
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        $mbLastOkCb->($fakeRes);
        $mbSeqCount = 2;

        # Do NOT negative-cache MusicBrainz HTML error pages or JSON {"error":...} payloads as year=0
        my $mbQBad  = MockTrack->new(id => 933, url => 'file:///music/Yr/QBad.flac',  title => 'Bad Resp',  artist => 'Act Bad',  album => 'A', genre => 'Pop', secs => 200, year => 0);
        my $mbQErr  = MockTrack->new(id => 934, url => 'file:///music/Yr/QErr.flac',  title => 'Err Resp',  artist => 'Act Err',  album => 'B', genre => 'Pop', secs => 200, year => 0);
        my $mbQGood = MockTrack->new(id => 935, url => 'file:///music/Yr/QGood.flac', title => 'Good Resp', artist => 'Act Good', album => 'C', genre => 'Pop', secs => 200, year => 0);
        Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($mbQBad);
        Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($mbQErr);
        Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($mbQGood);
        $fakeNow += 4;
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        is($mbSeqCount, 3, 'MusicBrainz dispatches HTML-test item');
        $mbLastOkCb->(bless { _content => '<html>502 Bad Gateway</html>' }, 'MockMbRes');
        is(Plugins::OmniFlow::Plugin::_cacheGet(Plugins::OmniFlow::Plugin::_getMusicBrainzYearCacheKey($mbQBad)), undef, 'MusicBrainz HTML error page is NOT cached as year=0');
        $fakeNow += 4;
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        is($mbSeqCount, 4, 'MusicBrainz queue advances after invalid HTML payload');
        $mbLastOkCb->(bless { _content => '{"error":"Service temporarily unavailable"}' }, 'MockMbRes');
        is(Plugins::OmniFlow::Plugin::_cacheGet(Plugins::OmniFlow::Plugin::_getMusicBrainzYearCacheKey($mbQErr)), undef, 'MusicBrainz JSON error payload is NOT cached as year=0');
        $fakeNow += 4;
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        is($mbSeqCount, 5, 'MusicBrainz queue advances after JSON error payload');
        $mbLastOkCb->($fakeRes);
        my $mbGoodCached = Plugins::OmniFlow::Plugin::_cacheGet(Plugins::OmniFlow::Plugin::_getMusicBrainzYearCacheKey($mbQGood));
        is((ref $mbGoodCached eq 'HASH' ? $mbGoodCached->{year} : 0), 1985, 'MusicBrainz valid response after drain caches year=1985 for $mbQGood');

        # Prefer original studio release-group over later compilations/remasters & skip low-score hits
        is(
            Plugins::OmniFlow::Plugin::_extractEarliestYearFromMusicBrainz({
                recordings => [
                    {
                        score => 95,
                        'first-release-date' => '1995-01-01',
                        releases => [
                            { date => '1995-01-01', 'release-group' => { 'primary-type' => 'Album', 'secondary-types' => ['Compilation'] } },
                        ],
                    },
                    {
                        score => 100,
                        'first-release-date' => '1989-09-25',
                        releases => [
                            { date => '1989-09-25', 'release-group' => { 'primary-type' => 'Album', 'secondary-types' => [] } },
                        ],
                    },
                    {
                        score => 40,
                        'first-release-date' => '1965-01-01',
                        releases => [
                            { date => '1965-01-01', 'release-group' => { 'primary-type' => 'Album', 'secondary-types' => [] } },
                        ],
                    },
                ],
            }),
            1989,
            'prefers original studio album year (1989) over compilation (1995) and low-score match (1965)'
        );
        # Fallback to compilation year if no original studio release exists
        is(
            Plugins::OmniFlow::Plugin::_extractEarliestYearFromMusicBrainz({
                recordings => [
                    {
                        score => 90,
                        'first-release-date' => '1994-05-01',
                        releases => [
                            { date => '1994-05-01', 'release-group' => { 'primary-type' => 'Album', 'secondary-types' => ['Compilation'] } },
                        ],
                    },
                ],
            }),
            1994,
            'falls back to compilation year when no original studio release exists'
        );
        # Verify cleaned query strips remix suffix and uses limit=10
        my $mbRemix = MockTrack->new(id => 933, url => 'file:///music/Yr/Remix.flac', title => 'All Right Now (Bob Clearmountain remix)', artist => 'Free', album => 'Single', genre => 'Rock', secs => 220, year => 0);
        my $capturedMbUrl = '';
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            my ($self, $url) = @_;
            $capturedMbUrl = $url || '';
            $mbSeqCount++;
            return 1;
        };
        $fakeNow += 10;
        Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($mbRemix);
        for (1..4) {
            Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
            last if $capturedMbUrl =~ /All(?:%20|\+)Right/i;
            $mbLastOkCb->($fakeRes);
            $fakeNow += 5;
        }
        ok($capturedMbUrl =~ /limit=10/, 'MusicBrainz search uses limit=10');
        ok($capturedMbUrl !~ /Clearmountain/i, 'MusicBrainz search strips remix suffix for cleaner matching');

        # Verify 5 consecutive 503 responses trigger the 300s (5-minute) circuit-breaker pause
        $mbLastOkCb->($fakeRes);
        my $pauseDelay = 0;
        local *Slim::Utils::Timers::setTimer = sub {
            my ($obj, $when, $cb) = @_;
            $pauseDelay = $when - $fakeNow;
            return 1;
        };
        local *Slim::Networking::SimpleAsyncHTTP::get = sub { return 1; };
        for my $i (1..5) {
            my $mbP = MockTrack->new(id => 940 + $i, url => "file:///music/Yr/P$i.flac", title => "Pause $i", artist => "Act $i", album => "A", genre => "Pop", secs => 200, year => 0);
            Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($mbP);
            $fakeNow += 310;
            Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
            {
                no warnings 'once';
                local *MockMbErrHttp::code = sub { return undef; };
                local *MockMbErrRes::code  = sub { return $_[0]->{_code}; };
                $mbLastErrCb->(bless({}, 'MockMbErrHttp'), 'Temporary upstream error', bless({ _code => 503 }, 'MockMbErrRes'));
            }
        }
        ok($pauseDelay >= 299 && $pauseDelay <= 301, "5 consecutive 503s trigger 300s pause (got=$pauseDelay)");
    }

    # Backup & Restore (v1.2.3): exportBackupData, importBackupData (merge/replace/full), secret safety, HTTP POST & CSRF
    {
        local $main::PREFS{musicipHost} = '192.168.1.5';
        local $main::PREFS{musicipPort} = 10002;
        local $main::PREFS{blissHost} = '127.0.0.1';
        local $main::PREFS{blissPort} = 12000;
        local $main::PREFS{httpTimeoutSec} = 10;
        local $main::PREFS{ratingSource} = 'lms_persistent';
        local $main::PREFS{musicipPathPrefix} = 'M:\\Audio';
        local $main::PREFS{lmsPathPrefix} = '/music';
        local $main::PREFS{tasteCacheHours} = 24;
        local $main::PREFS{popularityCacheDays} = 30;
        local $main::PREFS{yearCacheDays} = 90;
        local $main::PREFS{listenbrainzUsername} = 'cypher_lb';
        local $main::PREFS{lastfmUsername} = 'cypher_lfm';
        local $main::PREFS{lastfmApiKey} = 'keep-secret-key';
        local $main::PREFS{debugLogging} = 1;
        local $main::PREFS{defaultProfileId} = 'default';
        local $main::PREFS{profilesJson} = '[{"id":"default","name":"Default Flow","mixSource":"musicip","minRating":60}]';

        my $safeExp = Plugins::OmniFlow::Plugin::exportBackupData();
        is($safeExp->{schema}, 'omniflow-backup-v1', 'exportBackupData uses omniflow-backup-v1 schema');
        ok(!exists $safeExp->{general}{lastfmApiKey}, 'exportBackupData omits lastfmApiKey by default');
        is($safeExp->{general}{musicipPathPrefix}, 'M:\\Audio', 'exportBackupData preserves Windows path prefix');
        is(scalar(@{$safeExp->{profiles} || []}), 1, 'exportBackupData exports active profiles');

        my $secExp = Plugins::OmniFlow::Plugin::exportBackupData({ includeSecrets => 1 });
        is($secExp->{general}{lastfmApiKey}, 'keep-secret-key', 'exportBackupData includes lastfmApiKey when includeSecrets=1');

        my $badJson = Plugins::OmniFlow::Plugin::importBackupData({ json => '{not json', mode => 'full' });
        is($badJson->{error}, 'invalid_json', 'importBackupData rejects malformed JSON');

        my $badSchema = Plugins::OmniFlow::Plugin::importBackupData({ json => '{"schema":"other-app-v1","profiles":[{"name":"X"}]}', mode => 'full' });
        is($badSchema->{error}, 'unsupported_schema', 'importBackupData rejects non-OmniFlow schemas');

        my $emptyProfs = Plugins::OmniFlow::Plugin::importBackupData({ json => '{"schema":"omniflow-backup-v1","profiles":[]}', mode => 'full' });
        is($emptyProfs->{error}, 'no_profiles', 'importBackupData rejects empty profiles');

        my $payloadJson = '{"schema":"omniflow-backup-v1","defaultProfileId":"chill","general":{"musicipHost":"10.0.0.88","musicipPort":99999,"ratingSource":"trackstat","debugLogging":0},"profiles":[{"id":"chill","name":"Chill Night","mixSource":"bliss","minRating":80}]}';

        my $mergeRes = Plugins::OmniFlow::Plugin::importBackupData({ json => $payloadJson, mode => 'merge_profiles' });
        is($mergeRes->{status}, 'ok', 'importBackupData merge_profiles succeeds');
        is($mergeRes->{profileCount}, 2, 'merge_profiles keeps existing profile and adds new one');
        is($mergeRes->{generalRestored}, 0, 'merge_profiles leaves general settings untouched');
        is($main::PREFS{musicipHost}, '192.168.1.5', 'merge_profiles preserves current musicipHost');

        my $replaceRes = Plugins::OmniFlow::Plugin::importBackupData({ json => $payloadJson, mode => 'replace_profiles' });
        is($replaceRes->{status}, 'ok', 'importBackupData replace_profiles succeeds');
        is($replaceRes->{profileCount}, 1, 'replace_profiles replaces profiles array');
        is($main::PREFS{defaultProfileId}, 'chill', 'replace_profiles updates defaultProfileId');
        is($main::PREFS{musicipHost}, '192.168.1.5', 'replace_profiles preserves current musicipHost');

        local @main::REGISTERED_HANDLERS = ();
        my $fullRes = Plugins::OmniFlow::Plugin::importBackupData({ json => $payloadJson, mode => 'full' });
        is($fullRes->{status}, 'ok', 'importBackupData full restore succeeds');
        is($fullRes->{generalRestored}, 1, 'full restore marks generalRestored=1');
        is($main::PREFS{musicipHost}, '10.0.0.88', 'full restore updates musicipHost');
        is($main::PREFS{musicipPort}, 65535, 'full restore clamps musicipPort to 65535');
        is($main::PREFS{ratingSource}, 'trackstat', 'full restore updates ratingSource');
        is($main::PREFS{debugLogging}, 0, 'full restore updates debugLogging');
        is($main::PREFS{lastfmApiKey}, 'keep-secret-key', 'full restore without key preserves existing lastfmApiKey');
        ok(scalar(grep { $_ eq 'PLUGIN_OMNIFLOW_PROFILE_CHILL' } @main::REGISTERED_HANDLERS) > 0, 'importBackupData re-registers restored DSTM profile handlers');

        # HTTP POST + CSRF guard checks for backup endpoints
        my $expGetRes = MockWebResponse->new;
        Plugins::OmniFlow::Plugin::_handleWebBackupExport(undef, {}, undef, MockHttpConn->new('GET'), $expGetRes);
        is($expGetRes->code, 405, '_handleWebBackupExport rejects GET with HTTP 405');

        my $expPostRes = MockWebResponse->new;
        my $expBody = Plugins::OmniFlow::Plugin::_handleWebBackupExport(undef, {}, undef, MockHttpConn->new('POST'), $expPostRes);
        is($expPostRes->code, 200, '_handleWebBackupExport accepts POST with HTTP 200');
        ok($$expBody =~ /omniflow-backup-v1/, '_handleWebBackupExport returns omniflow-backup-v1 JSON');

        my $impGetRes = MockWebResponse->new;
        Plugins::OmniFlow::Plugin::_handleWebBackupImport(undef, { backupJson => $payloadJson }, undef, MockHttpConn->new('GET'), $impGetRes);
        is($impGetRes->code, 405, '_handleWebBackupImport rejects GET with HTTP 405');

        my $impBadRes = MockWebResponse->new;
        Plugins::OmniFlow::Plugin::_handleWebBackupImport(undef, { backupJson => '{bad' }, undef, MockHttpConn->new('POST'), $impBadRes);
        is($impBadRes->code, 400, '_handleWebBackupImport rejects invalid JSON with HTTP 400');

        my $impOkRes = MockWebResponse->new;
        Plugins::OmniFlow::Plugin::_handleWebBackupImport(undef, { backupJson => $payloadJson, mode => 'full' }, undef, MockHttpConn->new('POST'), $impOkRes);
        is($impOkRes->code, 200, '_handleWebBackupImport accepts valid backup POST with HTTP 200');

        my $badModeRes = Plugins::OmniFlow::Plugin::importBackupData({ json => $payloadJson, mode => 'bogus_mode' });
        is($badModeRes->{status}, 'error', 'importBackupData rejects unknown mode with error status');
        is($badModeRes->{error}, 'invalid_mode', 'importBackupData returns invalid_mode for unknown mode');

        local $main::PREFS{musicipHost} = '192.168.1.5';
        my $impBadModeRes = MockWebResponse->new;
        Plugins::OmniFlow::Plugin::_handleWebBackupImport(undef, { backupJson => $payloadJson, mode => 'bogus_mode' }, undef, MockHttpConn->new('POST'), $impBadModeRes);
        is($impBadModeRes->code, 400, '_handleWebBackupImport rejects unknown mode with HTTP 400');
        is($main::PREFS{musicipHost}, '192.168.1.5', '_handleWebBackupImport with unknown mode does not overwrite general settings');

        local $OmniFlow::TestMocks::MOCK_WEBUI = 1;
        local @main::PROTECTED_URIS = ();
        local %main::REGISTERED_PAGES = ();
        Plugins::OmniFlow::Plugin->initPlugin();
        ok(scalar(grep { $_ =~ m{backup/export\.json$} } @main::PROTECTED_URIS) > 0, 'initPlugin registers CSRF protection on backup/export.json');
        ok(scalar(grep { $_ =~ m{backup/import\.json$} } @main::PROTECTED_URIS) > 0, 'initPlugin registers CSRF protection on backup/import.json');

        {
            no warnings 'redefine';
            local @main::LOG_MESSAGES = ();
            local *Slim::Web::Pages::addPageFunction = sub { die 'simulated_route_failure'; };
            Plugins::OmniFlow::Plugin->initPlugin();
            ok(scalar(grep { $_->[0] eq 'ERROR' && $_->[1] =~ /simulated_route_failure/ } @main::LOG_MESSAGES) > 0, 'initPlugin logs web route registration eval errors instead of swallowing silently');
        }

        # v1.2.4 hardening checks: strict includeSecrets, merge added/replaced counts, whitelist + round-trip + clamps, HTTP 500 on export error
        for my $falsy ('false', 'no', '0', '') {
            my $noSec = Plugins::OmniFlow::Plugin::exportBackupData({ includeSecrets => $falsy });
            ok(!exists $noSec->{general}{lastfmApiKey}, "exportBackupData omits lastfmApiKey for includeSecrets='$falsy'");
        }
        my $incFalseRes = MockWebResponse->new;
        my $incFalseBody = Plugins::OmniFlow::Plugin::_handleWebBackupExport(undef, { includeSecrets => 'false' }, undef, MockHttpConn->new('POST'), $incFalseRes);
        is($incFalseRes->code, 200, '_handleWebBackupExport accepts includeSecrets=false with HTTP 200');
        ok($$incFalseBody !~ /keep-secret-key/, '_handleWebBackupExport omits lastfmApiKey when includeSecrets=false');

        local $main::PREFS{profilesJson} = '[{"id":"default","name":"Default Flow","mixSource":"musicip","minRating":60}]';
        my $mergeCountsJson = '{"schema":"omniflow-backup-v1","profiles":[{"id":"default","name":"Default Updated","mixSource":"musicip","minRating":70,"mixSize":999999,"maxRetries":-5,"unratedRatioCount":75,"tracksToAdd":99,"evilExtraKey":"should_drop"},{"id":"night","name":"Night Flow","mixSource":"bliss","minRating":80}]}';
        my $mcRes = Plugins::OmniFlow::Plugin::importBackupData({ json => $mergeCountsJson, mode => 'merge_profiles' });
        is($mcRes->{status}, 'ok', 'merge_profiles with mixed existing+new IDs succeeds');
        is($mcRes->{addedCount}, 1, 'merge_profiles reports addedCount=1 for new profile');
        is($mcRes->{replacedCount}, 1, 'merge_profiles reports replacedCount=1 for existing profile');
        is($mcRes->{profileCount}, 2, 'merge_profiles reports profileCount=2 total');

        local @main::LOG_MESSAGES = ();
        my $sanitizedProfs = Plugins::OmniFlow::Plugin::_getProfiles();
        my ($defProf) = grep { $_->{id} eq 'default' } @$sanitizedProfs;
        ok(defined $defProf && !exists $defProf->{evilExtraKey}, '_sanitizeProfile drops unknown keys outside _buildLegacyProfile whitelist');
        is($defProf->{mixSize}, 200, '_sanitizeProfile clamps mixSize=999999 down to 200 (unified UI/server bound)');
        is($defProf->{maxRetries}, 1, '_sanitizeProfile clamps maxRetries=-5 up to 1 (unified UI/server bound)');
        is($defProf->{unratedRatioCount}, 75, '_sanitizeProfile keeps unratedRatioCount=75 (unified UI/server bound 1..100)');
        is($defProf->{tracksToAdd}, 20, '_sanitizeProfile clamps tracksToAdd=99 down to 20 (unified UI/server bound)');
        local @main::LOG_MESSAGES = ();
        Plugins::OmniFlow::Plugin::_sanitizeProfile({ id => 'clamp-log-test', mixSize => 999999 }, 'clamp-log-test');
        my @clampLogs = grep { $_->[0] eq 'INFO' && $_->[1] =~ /Clamped profile 'clamp-log-test' field mixSize from 999999 to 200/ } @main::LOG_MESSAGES;
        is(scalar(@clampLogs), 1, '_sanitizeProfile logs info notice once when clamping out-of-range value');
        local @main::LOG_MESSAGES = ();
        Plugins::OmniFlow::Plugin::_sanitizeProfile({ id => 'clamp-log-test', mixSize => 999999 }, 'clamp-log-test');
        my @clampLogsDup = grep { $_->[0] eq 'INFO' && $_->[1] =~ /Clamped profile 'clamp-log-test' field mixSize from 999999 to 200/ } @main::LOG_MESSAGES;
        is(scalar(@clampLogsDup), 0, '_sanitizeProfile deduplicates repeated clamp info notices');

        # Round-trip EVERY key defined in _buildLegacyProfile() AND shipped default profilesJson through export -> import
        my $legacyBase = Plugins::OmniFlow::Plugin::_buildLegacyProfile();
        my @legacyKeys = sort keys %$legacyBase;
        my $rtExp = Plugins::OmniFlow::Plugin::exportBackupData();
        my $rtJson = Plugins::OmniFlow::Plugin::to_json($rtExp);
        my $rtImp = Plugins::OmniFlow::Plugin::importBackupData({ json => $rtJson, mode => 'replace_profiles' });
        is($rtImp->{status}, 'ok', 'round-trip export->import succeeds');
        my $rtAfter = Plugins::OmniFlow::Plugin::_getProfiles()->[0];
        my @missingRt = grep { !exists $rtAfter->{$_} } @legacyKeys;
        is(scalar(@missingRt), 0, 'round-trip preserves all ' . scalar(@legacyKeys) . ' _buildLegacyProfile keys (missing: ' . join(',', @missingRt) . ')');

        my $shippedJson = '[{"id":"default","name":"Default Flow","ezMode":false,"ezLevel":4,"mixSource":"musicip","minRating":60,"unratedMode":"exclude","unratedRatioCount":1,"unratedRatioInterval":10,"trackRepeatDays":7,"dedupeSongVersions":false,"excludedGenres":"","excludedArtists":"","excludedPathPatterns":"","excludedTitleKeywords":"","excludedTracks":"","excludeCompilations":false,"minDurationSec":90,"maxDurationSec":720,"minYear":0,"maxYear":0,"unknownYearMode":"allow","yearSource":"tag_then_musicbrainz","mixSize":50,"tracksToAdd":2,"style":140,"variety":3,"mixGenre":false,"rejectSize":12,"rejectType":"tracks","artistCooldown":6,"albumCooldown":4,"trackCooldown":20,"genreCooldown":0,"journeyMode":"off","driftStrength":40,"seedJumpInterval":5,"genreJourney":"","genreJourneySteps":3,"genreFamilies":true,"maxRetries":3,"fallbackBehavior":"retry_next_seed","tasteSource":"off","tasteWeight":25,"tasteRange":"year","tasteLevel":"artist","popularityMode":"off","popularityStrictness":"normal","popularitySource":"auto","artistTrackFocus":"off","artistTopLimit":5,"libraryViewMode":"all","libraryViewId":"","ratingBiasTarget":80,"ratingBiasPct":0,"lastPlayedBiasMode":"off","lastPlayedBiasStrength":0,"playCountBiasMode":"off","playCountBiasStrength":0,"addedBiasMode":"off","addedBiasStrength":0,"addedWindowValue":0,"addedWindowUnit":"years","playbackMode":"tracks","albumMinTracks":3,"albumMaxTracks":25,"albumMaxSeedTracks":20,"albumLibraryViewMode":"all","albumRepeatMaxPct":0,"albumFallbackMode":"auto_then_genre","albumsToAdd":1,"albumHighlightsCount":4,"albumHighlightsOrder":"album_order","hitsSimilarCount":12,"hitsPlaylistLength":40,"songVersionPreference":"none","audiomuseEngine":"musicnn","audiomuseMoodSimilarity":true,"audiomuseVocalMode":"mixed","audiomuseRadiusSimilarity":false,"audiomuseRadialSpread":0.35,"audiomuseTextQuery":"","audiomuseAlchemyTemp":1,"audiomuseAlchemySubtractExcluded":false,"audiomuseAlchemySubtractDist":0.2},{"id":"focus","name":"Focus","ezMode":false,"ezLevel":4,"mixSource":"musicip","minRating":70,"unratedMode":"exclude","unratedRatioCount":1,"unratedRatioInterval":10,"trackRepeatDays":14,"dedupeSongVersions":false,"excludedGenres":"","excludedArtists":"","excludedPathPatterns":"","excludedTitleKeywords":"demo, live, interlude, soundcheck","excludedTracks":"","excludeCompilations":true,"minDurationSec":180,"maxDurationSec":600,"minYear":0,"maxYear":0,"unknownYearMode":"allow","yearSource":"tag_then_musicbrainz","mixSize":60,"tracksToAdd":2,"style":170,"variety":2,"mixGenre":true,"rejectSize":14,"rejectType":"tracks","artistCooldown":8,"albumCooldown":5,"trackCooldown":25,"genreCooldown":0,"journeyMode":"off","driftStrength":40,"seedJumpInterval":5,"genreJourney":"","genreJourneySteps":3,"genreFamilies":true,"maxRetries":3,"fallbackBehavior":"retry_next_seed","tasteSource":"off","tasteWeight":20,"tasteRange":"year","tasteLevel":"artist","popularityMode":"off","popularityStrictness":"normal","popularitySource":"auto","artistTrackFocus":"off","artistTopLimit":5,"libraryViewMode":"all","libraryViewId":"","ratingBiasTarget":80,"ratingBiasPct":0,"lastPlayedBiasMode":"off","lastPlayedBiasStrength":0,"playCountBiasMode":"off","playCountBiasStrength":0,"addedBiasMode":"off","addedBiasStrength":0,"addedWindowValue":0,"addedWindowUnit":"years","playbackMode":"tracks","albumMinTracks":3,"albumMaxTracks":25,"albumMaxSeedTracks":20,"albumLibraryViewMode":"all","albumRepeatMaxPct":0,"albumFallbackMode":"auto_then_genre","albumsToAdd":1,"albumHighlightsCount":4,"albumHighlightsOrder":"album_order","hitsSimilarCount":12,"hitsPlaylistLength":40,"songVersionPreference":"none","audiomuseEngine":"musicnn","audiomuseMoodSimilarity":true,"audiomuseVocalMode":"mixed","audiomuseRadiusSimilarity":false,"audiomuseRadialSpread":0.35,"audiomuseTextQuery":"","audiomuseAlchemyTemp":1,"audiomuseAlchemySubtractExcluded":false,"audiomuseAlchemySubtractDist":0.2},{"id":"discovery","name":"Discovery","ezMode":false,"ezLevel":4,"mixSource":"musicip","minRating":60,"unratedMode":"ratio","unratedRatioCount":1,"unratedRatioInterval":4,"trackRepeatDays":7,"dedupeSongVersions":false,"excludedGenres":"","excludedArtists":"","excludedPathPatterns":"","excludedTitleKeywords":"","excludedTracks":"","excludeCompilations":false,"minDurationSec":90,"maxDurationSec":720,"minYear":0,"maxYear":0,"unknownYearMode":"allow","yearSource":"tag_then_musicbrainz","mixSize":80,"tracksToAdd":2,"style":110,"variety":5,"mixGenre":false,"rejectSize":10,"rejectType":"tracks","artistCooldown":6,"albumCooldown":4,"trackCooldown":20,"genreCooldown":2,"journeyMode":"drift","driftStrength":45,"seedJumpInterval":5,"genreJourney":"","genreJourneySteps":3,"genreFamilies":true,"maxRetries":3,"fallbackBehavior":"widen_variety","tasteSource":"off","tasteWeight":30,"tasteRange":"month","tasteLevel":"artist","popularityMode":"off","popularityStrictness":"normal","popularitySource":"auto","artistTrackFocus":"off","artistTopLimit":5,"libraryViewMode":"all","libraryViewId":"","ratingBiasTarget":80,"ratingBiasPct":0,"lastPlayedBiasMode":"off","lastPlayedBiasStrength":0,"playCountBiasMode":"off","playCountBiasStrength":0,"addedBiasMode":"off","addedBiasStrength":0,"addedWindowValue":0,"addedWindowUnit":"years","playbackMode":"tracks","albumMinTracks":3,"albumMaxTracks":25,"albumMaxSeedTracks":20,"albumLibraryViewMode":"all","albumRepeatMaxPct":0,"albumFallbackMode":"auto_then_genre","albumsToAdd":1,"albumHighlightsCount":4,"albumHighlightsOrder":"album_order","hitsSimilarCount":12,"hitsPlaylistLength":40,"songVersionPreference":"none","audiomuseEngine":"musicnn","audiomuseMoodSimilarity":true,"audiomuseVocalMode":"mixed","audiomuseRadiusSimilarity":false,"audiomuseRadialSpread":0.35,"audiomuseTextQuery":"","audiomuseAlchemyTemp":1,"audiomuseAlchemySubtractExcluded":false,"audiomuseAlchemySubtractDist":0.2}]';
        my $shippedRaw = eval { Plugins::OmniFlow::Plugin::from_json($shippedJson) } || [];
        my %shippedKeySet;
        for my $sp (@$shippedRaw) {
            next unless ref $sp eq 'HASH';
            $shippedKeySet{$_} = 1 for keys %$sp;
        }
        my @shippedMissing = sort grep { !exists $legacyBase->{$_} } keys %shippedKeySet;
        is(scalar(@shippedMissing), 0, 'shipped profilesJson contains zero unknown keys dropped by whitelist (unknown: ' . join(',', @shippedMissing) . ')');
        my @profilesWithoutTasteLevel = map { $_->{id} || '?' } grep { ref $_ eq 'HASH' && !exists $_->{tasteLevel} } @$shippedRaw;
        is(scalar(@profilesWithoutTasteLevel), 0, 'all shipped profiles explicitly define tasteLevel (missing: ' . join(',', @profilesWithoutTasteLevel) . ')');
        my $pmPath = abs_path(dirname(__FILE__) . '/../OmniFlow/Plugin.pm');
        my $pmProfilesJson;
        if (defined $pmPath && open my $pmFh, '<', $pmPath) {
            local $/;
            my $pmSrc = <$pmFh>;
            close $pmFh;
            if ($pmSrc =~ /profilesJson\s*=>\s*'((?:\\.|[^'])*)'/s) {
                $pmProfilesJson = $1;
                $pmProfilesJson =~ s/\\'/'/g;
                $pmProfilesJson =~ s/\\\\/\\/g;
            }
        }
        my $pmProfilesParsed = defined $pmProfilesJson ? (eval { Plugins::OmniFlow::Plugin::from_json($pmProfilesJson) } || []) : [];
        my @pmMissingTaste = map { $_->{id} || '?' } grep { ref $_ eq 'HASH' && !exists $_->{tasteLevel} } @$pmProfilesParsed;
        is(scalar(@$pmProfilesParsed), scalar(@$shippedRaw), 'Plugin.pm default profilesJson parses to same profile count as test shippedJson');
        is(scalar(@pmMissingTaste), 0, 'Plugin.pm default profiles explicitly define tasteLevel (missing: ' . join(',', @pmMissingTaste) . ')');

        # N4-v1.2.2: %activeStates clears on BOTH exception and normal _finalizeSelection
        Plugins::OmniFlow::Plugin::shutdownPlugin();
        my $stNorm = { client => $lvClient, profile => $legacyBase, libraryId => '', seeds => [], attempt => 0, maxRetries => 1, wanted => 1, selected => [], fallbackUnrated => [], seenUrls => {}, skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 }, cb => sub {} };
        my $dummySub = sub {};
        Plugins::OmniFlow::Plugin::_registerStateTimer($stNorm, $stNorm, $dummySub);
        is(Plugins::OmniFlow::Plugin::_activeStateCount(), 1, 'N4: _registerStateTimer tracks active state');
        Plugins::OmniFlow::Plugin::_finalizeSelection($stNorm);
        is(Plugins::OmniFlow::Plugin::_activeStateCount(), 0, 'N4: _finalizeSelection clears active state');

        my $stErr = { %$stNorm, finalized => 0, _timers => [], cb => sub {} };
        Plugins::OmniFlow::Plugin::_registerStateTimer($stErr, $stErr, $dummySub);
        is(Plugins::OmniFlow::Plugin::_activeStateCount(), 1, 'N4: _registerStateTimer tracks state before exception');
        Plugins::OmniFlow::Plugin::_runGuarded($stErr, 'N4 active state leak test', sub { die 'boom' });
        is(Plugins::OmniFlow::Plugin::_activeStateCount(), 0, 'N4: _runGuarded clears active state on exception');

        # N6-v1.2.1: verify _safeCacheKey percent-encodes wide Unicode into pure ASCII bytes with no utf8 flag
        my $encKey = Plugins::OmniFlow::Plugin::_safeCacheKey('deezer_pop_' . chr(0x00ED) . chr(0x0159) . chr(0x2019) . chr(0x68B6));
        ok(!utf8::is_utf8($encKey) && $encKey !~ /[^\x00-\x7F]/ && $encKey =~ /%[0-9A-F]{2}/, 'N6: _safeCacheKey emits percent-encoded pure ASCII octets');

        # A5: Bliss HTTP 404/405 falls back to LMS BlissMixer plugin, while HTTP 500 does NOT.
        # Mirrors SimpleAsyncHTTP's real 3-arg error callback: ($httpObj, $statusLine, $httpResponse).
        {
            no warnings 'redefine';
            local $main::PREFS{blissHost} = '127.0.0.1';
            local $main::PREFS{blissPort} = 12005;
            my $cliCalls = 0;
            my $lastErrCb;
            local *Slim::Utils::PluginManager::isEnabled = sub { return 1; };
            local *Plugins::OmniFlow::Plugin::_fetchBlissMixerCli = sub { $cliCalls++; return 1; };
            local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub { return 1; };
            local *Slim::Networking::SimpleAsyncHTTP::new = sub {
                my ($class, $okCb, $errCb) = @_;
                $lastErrCb = $errCb;
                return bless {}, $class;
            };
            local *Slim::Networking::SimpleAsyncHTTP::post = sub { return 1; };
            my $mkHttp = sub { return bless { _code => undef }, 'MockA5Http'; };
            my $mkRes  = sub { my ($c) = @_; return bless { _code => $c }, 'MockA5Res'; };
            no warnings 'once';
            local *MockA5Http::code = sub { return $_[0]->{_code}; };
            local *MockA5Res::code  = sub { return $_[0]->{_code}; };
            my $bSeed = MockTrack->new(id => 995, url => 'file:///music/Bliss/404.flac', title => 'B404', artist => 'Art');
            my $bState404 = {
                client => $lvClient, profile => { %$legacyBase, mixSource => 'bliss' }, libraryId => '',
                seeds => [$bSeed], attempt => 0, maxRetries => 1, wanted => 1, selected => [],
                fallbackUnrated => [], seenUrls => {}, skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 },
                cb => sub {},
            };
            Plugins::OmniFlow::Plugin::_fetchBlissMix($bState404);
            $lastErrCb->($mkHttp->(), '404 Not Found', $mkRes->(404));
            is($cliCalls, 1, 'A5: Bliss HTTP 404 falls back to LMS BlissMixer plugin (3-arg response->code)');

            my $bState404CodeOnly = { %$bState404, attempt => 0, blissHttpUnreachable => 0 };
            Plugins::OmniFlow::Plugin::_fetchBlissMix($bState404CodeOnly);
            $lastErrCb->($mkHttp->(), '', $mkRes->(404));
            is($cliCalls, 2, 'A5: Bliss HTTP 404 triggers fallback from response->code even with empty status text');

            my $bState405 = { %$bState404, attempt => 0, blissHttpUnreachable => 0 };
            Plugins::OmniFlow::Plugin::_fetchBlissMix($bState405);
            $lastErrCb->($mkHttp->(), '405 Method Not Allowed', $mkRes->(405));
            is($cliCalls, 3, 'A5: Bliss HTTP 405 falls back to LMS BlissMixer plugin');

            my $bState500 = { %$bState404, attempt => 0, blissHttpUnreachable => 0 };
            Plugins::OmniFlow::Plugin::_fetchBlissMix($bState500);
            $lastErrCb->($mkHttp->(), '500 Internal Server Error', $mkRes->(500));
            is($cliCalls, 3, 'A5: Bliss HTTP 500 does NOT fall back to LMS BlissMixer plugin');
        }

        # _handleWebBackupExport returns HTTP 500 when exportBackupData dies
        {
            no warnings 'redefine';
            local *Plugins::OmniFlow::Plugin::exportBackupData = sub { die 'simulated export failure'; };
            my $errRes = MockWebResponse->new;
            my $errBody = Plugins::OmniFlow::Plugin::_handleWebBackupExport(undef, {}, undef, MockHttpConn->new('POST'), $errRes);
            is($errRes->code, 500, '_handleWebBackupExport returns HTTP 500 on internal error');
            ok($$errBody =~ /internal_error/, '_handleWebBackupExport returns internal_error payload on 500');
        }

        # Cooldown snapshot ordering regression: pre-existing playlist tracks must NOT
        # push newly queued OmniFlow tracks out of artist/album/track cooldown windows.
        {
            my $cdClient = MockClient->new('cd-order-client');
            my @oldQueue;
            for my $idx (1 .. 8) {
                my $old = MockTrack->new(
                    id     => 9100 + $idx,
                    url    => "file:///music/Old/track_$idx.flac",
                    title  => "Old Track $idx",
                    artist => "Old Artist $idx",
                    album  => "Old Album $idx",
                );
                $main::TRACKS_BY_URL{$old->url} = $old;
                push @oldQueue, $old;
            }
            my $trimmedHist = MockTrack->new(id => 9200, url => 'file:///music/Old/trimmed_hist.flac', title => 'Trimmed History', artist => 'History Act', album => 'History Album');
            my $bruce1 = MockTrack->new(id => 9201, url => 'file:///music/Bruce/soul_driver.flac', title => 'Soul Driver', artist => 'Bruce Springsteen', album => 'Human Touch');
            my $wilson = MockTrack->new(id => 9202, url => 'file:///music/Now18/hold_on.flac', title => 'Hold On', artist => 'Wilson Phillips', album => 'Now 18');
            my $bruce2 = MockTrack->new(id => 9203, url => 'file:///music/Bruce/the_river.flac', title => 'The River', artist => 'Bruce Springsteen', album => 'The River');
            my $bruceSameAlb = MockTrack->new(id => 9204, url => 'file:///music/Bruce/human_touch.flac', title => 'Human Touch', artist => 'Other Singer', album => 'Human Touch');
            $main::TRACKS_BY_URL{$_->url} = $_ for ($trimmedHist, $bruce1, $wilson, $bruce2, $bruceSameAlb);

            my $finCdState = {
                client          => $cdClient,
                cb              => sub {},
                finalized       => 0,
                profile         => { mixSource => 'musicip', unratedMode => 'exclude', fallbackBehavior => 'retry_next_seed', minRating => 60 },
                seeds           => [$oldQueue[-1]],
                attempt         => 1,
                maxRetries      => 1,
                wanted          => 3,
                selected        => [$trimmedHist, $bruce1, $wilson],
                fallbackUnrated => [],
                skipStats       => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 },
            };
            Plugins::OmniFlow::Plugin::_finalizeSelection($finCdState);

            local @main::PLAYLIST_ITEMS = (@oldQueue, $bruce1, $wilson);
            my $snapOrder = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($cdClient, [], [$wilson]);
            is(
                $snapOrder->{combined}->[0]{url},
                $trimmedHist->url,
                'Cooldown snapshot guard: trimmed history entry stays ahead of live playlist'
            );
            is(
                Plugins::OmniFlow::Plugin::_violatesCooldown($cdClient, $bruce2, [], { artistCooldown => 6, albumCooldown => 0, trackCooldown => 0, dedupeSongVersions => 0 }, $snapOrder),
                1,
                'Cooldown blocks repeat artist even after pre-existing long playlist tracks'
            );
            is(
                Plugins::OmniFlow::Plugin::_violatesCooldown($cdClient, $bruceSameAlb, [], { artistCooldown => 0, albumCooldown => 4, trackCooldown => 0, dedupeSongVersions => 0 }, $snapOrder),
                1,
                'Cooldown blocks repeat album even after pre-existing long playlist tracks'
            );
            is(
                Plugins::OmniFlow::Plugin::_violatesCooldown($cdClient, $bruce1, [], { artistCooldown => 0, albumCooldown => 0, trackCooldown => 2, dedupeSongVersions => 0 }, $snapOrder),
                1,
                'Cooldown blocks repeat track even after pre-existing long playlist tracks'
            );

            # P2 regression: duplicate playlist URLs must count once (latest position wins)
            my $dupClient = MockClient->new('cd-dup-client');
            local @main::PLAYLIST_ITEMS = ($bruce1, $wilson, $wilson);
            my $snapDup = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($dupClient, [], []);
            is(scalar(@{$snapDup->{combined}}), 2, 'Duplicate playlist URL deduplicated to 2 cooldown entries');
            is(
                Plugins::OmniFlow::Plugin::_violatesCooldown($dupClient, $bruce1, [], { artistCooldown => 0, albumCooldown => 0, trackCooldown => 2, dedupeSongVersions => 0 }, $snapDup),
                1,
                'Duplicate queue entry must not push earlier track out of cooldown window'
            );

            local @main::PLAYLIST_ITEMS = ($wilson, $bruce1, $wilson);
            my $snapDupLatest = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($dupClient, [], []);
            is(scalar(@{$snapDupLatest->{combined}}), 2, 'Non-adjacent duplicate playlist URL deduplicated to 2 entries');
            is($snapDupLatest->{combined}->[-1]{url}, $wilson->url, 'Duplicate playlist URL retains its latest queue position');

            # Artist cooldown normalization: 'The Rolling Stones' and 'Rolling Stones' share one cooldown
            my $stones1 = MockTrack->new(id => 9210, url => 'file:///music/Stones/gimme_shelter.flac', title => 'Gimme Shelter', artist => 'The Rolling Stones', album => 'Let It Bleed');
            my $stones2 = MockTrack->new(id => 9211, url => 'file:///music/Stones/we_love_you.flac', title => 'We Love You', artist => 'Rolling Stones', album => 'Through the Past');
            my $beatles1 = MockTrack->new(id => 9212, url => 'file:///music/Beatles/help.flac', title => 'Help!', artist => '  The   Beatles ', album => 'Help!');
            my $beatles2 = MockTrack->new(id => 9213, url => 'file:///music/Beatles/yesterday.flac', title => 'Yesterday', artist => 'Beatles', album => 'Help! 2');
            $main::TRACKS_BY_URL{$_->url} = $_ for ($stones1, $stones2, $beatles1, $beatles2);

            local @main::PLAYLIST_ITEMS = ($stones1, $wilson);
            my $snapStones = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($dupClient, [], []);
            is(
                Plugins::OmniFlow::Plugin::_violatesCooldown($dupClient, $stones2, [], { artistCooldown => 6, albumCooldown => 0, trackCooldown => 0, dedupeSongVersions => 0 }, $snapStones),
                1,
                'Artist cooldown treats The Rolling Stones and Rolling Stones as same artist'
            );

            my $legacySnap = {
                combined => [{ url => $beatles1->url, artist => '  the   beatles ', album => 'help!', songKey => '' }],
                seen     => { $beatles1->url => 1 },
                songKeys => {},
            };
            is(
                Plugins::OmniFlow::Plugin::_violatesCooldown($dupClient, $beatles2, [], { artistCooldown => 6, albumCooldown => 0, trackCooldown => 0, dedupeSongVersions => 0 }, $legacySnap),
                1,
                'Artist cooldown normalizes pre-existing history artist entries (leading The + extra spaces)'
            );

            # Artist key idempotency (incl. 'The The Band' double leading article)
            for my $case (
                ['The The Band',       'band'],
                ['The The',            'the'],
                ['The Rolling Stones', 'rolling stones'],
                ['  The   Beatles ',   'beatles'],
                ['the theatre',        'theatre'],
            ) {
                my $once  = Plugins::OmniFlow::Plugin::_normalizeArtistKey($case->[0]);
                my $twice = Plugins::OmniFlow::Plugin::_normalizeArtistKey($once);
                is($once,  $case->[1], "normalizeArtistKey('$case->[0]') => '$case->[1]'");
                is($twice, $once,      "normalizeArtistKey('$case->[0]') is idempotent");
            }
            my $theTheBand1 = MockTrack->new(id => 9214, url => 'file:///music/TTB/one.flac', title => 'One', artist => 'The The Band', album => 'First');
            my $theTheBand2 = MockTrack->new(id => 9215, url => 'file:///music/TTB/two.flac', title => 'Two', artist => 'The The Band', album => 'Second');
            $main::TRACKS_BY_URL{$_->url} = $_ for ($theTheBand1, $theTheBand2);
            local @main::PLAYLIST_ITEMS = ($theTheBand1, $wilson);
            my $snapTtb = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($dupClient, [], []);
            is(
                Plugins::OmniFlow::Plugin::_violatesCooldown($dupClient, $theTheBand2, [], { artistCooldown => 6, albumCooldown => 0, trackCooldown => 0, dedupeSongVersions => 0 }, $snapTtb),
                1,
                'Artist cooldown matches The The Band against itself after snapshot round-trip'
            );

            # Album cooldown normalization: trim + whitespace collapse
            my $alb1 = MockTrack->new(id => 9216, url => 'file:///music/Alb/a1.flac', title => 'Track A', artist => 'Singer One', album => '  Let   It Bleed ');
            my $alb2 = MockTrack->new(id => 9217, url => 'file:///music/Alb/a2.flac', title => 'Track B', artist => 'Singer Two', album => 'Let It Bleed');
            $main::TRACKS_BY_URL{$_->url} = $_ for ($alb1, $alb2);
            local @main::PLAYLIST_ITEMS = ($alb1, $wilson);
            my $snapAlb = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($dupClient, [], []);
            is(
                Plugins::OmniFlow::Plugin::_violatesCooldown($dupClient, $alb2, [], { artistCooldown => 0, albumCooldown => 4, trackCooldown => 0, dedupeSongVersions => 0 }, $snapAlb),
                1,
                'Album cooldown treats padded/multi-space album name as same album'
            );
            my $legacyAlbSnap = {
                combined => [{ url => $alb1->url, artist => 'singer one', album => '  let it bleed ', songKey => '' }],
                seen     => { $alb1->url => 1 },
                songKeys => {},
            };
            is(
                Plugins::OmniFlow::Plugin::_violatesCooldown($dupClient, $alb2, [], { artistCooldown => 0, albumCooldown => 4, trackCooldown => 0, dedupeSongVersions => 0 }, $legacyAlbSnap),
                1,
                'Album cooldown normalizes pre-existing unnormalized album entries'
            );
        }
    }
}

# Track-level taste scoring (ListenBrainz recordings + Last.fm user.getTopTracks + artist fallback)
{
    my $ttCache = Slim::Utils::Cache->new('omniflow');
    local $main::PREFS{listenbrainzUsername} = 'tt_lb_user';
    local $main::PREFS{lastfmUsername}       = 'tt_lfm_user';
    local $main::PREFS{lastfmApiKey}         = 'tt_secret_key_xyz';
    local $main::PREFS{tasteCacheHours}      = 24;

    # 1. artist-only mode must NOT call /recordings or user.gettoptracks
    my @ttGets;
    my @ttPosts;
    {
        no warnings 'redefine';
        local *MockDzRes::content = sub { return $_[0]->{_content}; };
        local *Slim::Networking::SimpleAsyncHTTP::new = sub {
            my ($class, $okCb, $errCb) = @_;
            return bless { ok => $okCb, err => $errCb }, $class;
        };
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            my ($self, $url) = @_;
            push @ttGets, { url => $url, ok => $self->{ok} };
            return 1;
        };
        local *Slim::Networking::SimpleAsyncHTTP::post = sub {
            my ($self, $url, @rest) = @_;
            my $body = $rest[-1] || '';
            push @ttPosts, { url => $url, body => $body, ok => $self->{ok} };
            return 1;
        };

        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'both', tasteRange => 'all_time', tasteLevel => 'artist' });
        ok(!grep({ $_->{url} =~ /\/recordings\b/ } @ttGets), 'artist-only mode does not call ListenBrainz /recordings');
        ok(!grep({ $_->{body} =~ /user\.gettoptracks/ } @ttPosts), 'artist-only mode does not call Last.fm user.gettoptracks');

        @ttGets = ();
        @ttPosts = ();
        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'both', tasteRange => 'all_time', tasteLevel => 'track' });
        my ($lbTrackReq) = grep { $_->{url} =~ m{/1/stats/user/tt_lb_user/recordings\?range=all_time&count=1000} } @ttGets;
        ok(defined $lbTrackReq, 'track mode requests ListenBrainz /recordings with count=1000');
        my ($lfmTrackReq) = grep { $_->{body} =~ /method=user\.gettoptracks/ && $_->{body} =~ /limit=500/ } @ttPosts;
        ok(defined $lfmTrackReq, 'track mode POSTs Last.fm user.gettoptracks with limit=500');
        ok(defined $lfmTrackReq && $lfmTrackReq->{url} !~ /tt_secret_key_xyz/, 'Last.fm top-tracks keeps api_key out of URL');
        ok(defined $lfmTrackReq && $lfmTrackReq->{body} =~ /api_key=tt_secret_key_xyz/, 'Last.fm top-tracks sends api_key in POST body');

        $lbTrackReq->{ok}->(bless { _content => '{"payload":{"recordings":[{"artist_name":"The Rolling Stones","track_name":"Gimme Shelter","listen_count":50},{"artist_name":"Rolling Stones","track_name":"Gimme Shelter (2009 Remaster)","listen_count":100},{"artist_name":"One Hit Band","track_name":"Golden Tune","listen_count":25}]}}' }, 'MockDzRes') if $lbTrackReq;
        $lfmTrackReq->{ok}->(bless { _content => '{"toptracks":{"track":[{"name":"Gimme Shelter","playcount":"80","artist":{"name":"The Rolling Stones"}},{"name":"Deep Gem","playcount":"40","artist":{"name":"Cult Act"}}]}}' }, 'MockDzRes') if $lfmTrackReq;

        my $lbMap = $ttCache->get('lb_tracks_tt_lb_user_all_time_1000');
        is($lbMap->{'rolling stones::gimme shelter'}, 100, 'ListenBrainz top-tracks keeps higher score across remaster duplicate');
        is($lbMap->{'one hit band::golden tune'}, 25, 'ListenBrainz top-tracks normalizes track scores 0-100');

        my $lfmMap = $ttCache->get('lfm_tracks_tt_lfm_user_all_time_500');
        is($lfmMap->{'rolling stones::gimme shelter'}, 100, 'Last.fm top-tracks caches normalized track score');
        is($lfmMap->{'cult act::deep gem'}, 50, 'Last.fm top-tracks caches secondary track score');
    }

    # 2. _getTasteScore behavior for artist / track / both (incl. fallback to artist)
    $ttCache->set('lb_artists_tt_lb_user_all_time_500', { 'rolling stones' => 60, 'favorite act' => 90 });
    $ttCache->set('lfm_artists_tt_lfm_user_all_time_250', { 'favorite act' => 70 });

    my $hitSong   = MockTrack->new(id => 9301, url => 'file:///music/TT/hit.flac',   title => 'Gimme Shelter', artist => 'The Rolling Stones', album => 'Let It Bleed');
    my $missSong  = MockTrack->new(id => 9302, url => 'file:///music/TT/miss.flac',  title => 'Unknown Track', artist => 'Favorite Act',       album => 'Album');
    my $oneHit    = MockTrack->new(id => 9303, url => 'file:///music/TT/one.flac',   title => 'Golden Tune',   artist => 'One Hit Band',       album => 'Single');

    is(Plugins::OmniFlow::Plugin::_getTasteScore($hitSong,  { tasteSource => 'both', tasteRange => 'all_time', tasteLevel => 'artist' }), 60, 'artist level returns artist score');
    is(Plugins::OmniFlow::Plugin::_getTasteScore($hitSong,  { tasteSource => 'both', tasteRange => 'all_time', tasteLevel => 'track' }), 100, 'track level averages LB and Last.fm track scores');
    is(Plugins::OmniFlow::Plugin::_getTasteScore($missSong, { tasteSource => 'both', tasteRange => 'all_time', tasteLevel => 'track' }),   0, 'track level returns 0 when track not in top tracks');
    is(Plugins::OmniFlow::Plugin::_getTasteScore($missSong, { tasteSource => 'both', tasteRange => 'all_time', tasteLevel => 'both' }),   80, 'both level falls back to averaged artist score when track misses');
    is(Plugins::OmniFlow::Plugin::_getTasteScore($oneHit,   { tasteSource => 'listenbrainz', tasteRange => 'all_time', tasteLevel => 'both' }), 25, 'both level uses track score when track hits even if artist missing');
    is(Plugins::OmniFlow::Plugin::_sanitizeProfile({ id => 'p', tasteLevel => 'invalid_val' })->{tasteLevel}, 'artist', '_sanitizeProfile clamps invalid tasteLevel to artist');
    is(Plugins::OmniFlow::Plugin::_getTasteCacheCount({ tasteSource => 'listenbrainz', tasteRange => 'all_time', tasteLevel => 'both' }), 4, '_getTasteCacheCount sums cached artists and tracks in both mode');

    # 3. Empty body / HTTP 204 caches an empty hashref with <= 3600s TTL instead of 24h lock or 60s retry loop
    {
        my @eGets;
        my $lastCacheTtl = -1;
        no warnings 'redefine';
        local *MockDzRes::content = sub { return $_[0]->{_content}; };
        local *Plugins::OmniFlow::Plugin::_cacheSet = sub {
            my ($k, $v, $ttl) = @_;
            $lastCacheTtl = $ttl if defined $ttl;
            return $ttCache->set(Plugins::OmniFlow::Plugin::_safeCacheKey($k), $v, $ttl);
        };
        local *Slim::Networking::SimpleAsyncHTTP::new = sub {
            my ($class, $okCb, $errCb) = @_;
            return bless { ok => $okCb, err => $errCb }, $class;
        };
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            my ($self, $url) = @_;
            push @eGets, { url => $url, ok => $self->{ok} };
            return 1;
        };
        delete $ttCache->{store}{'lb_tracks_tt_lb_user_month_1000'};
        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'listenbrainz', tasteRange => 'month', tasteLevel => 'track' });
        is(scalar(@eGets), 1, 'empty-body test triggers initial ListenBrainz recordings request');
        $eGets[0]->{ok}->(bless { _content => '' }, 'MockDzRes') if @eGets;
        my $emptyCached = $ttCache->get('lb_tracks_tt_lb_user_month_1000');
        ok(ref $emptyCached eq 'HASH' && scalar(keys %$emptyCached) == 0 && $lastCacheTtl == 3600, 'empty body / 204 caches empty hashref with 3600s (1h) TTL');
        @eGets = ();
        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'listenbrainz', tasteRange => 'month', tasteLevel => 'track' });
        is(scalar(@eGets), 0, 'cached empty hashref stops 60s retry loop');

        # 3b. API error JSON, malformed JSON, and non-HASH JSON cache {} with short TTL (<= 600s) instead of 24h or 60s retry loop
        my @errPosts;
        local *Slim::Networking::SimpleAsyncHTTP::post = sub {
            my ($self, $url, @rest) = @_;
            push @errPosts, { url => $url, ok => $self->{ok} };
            return 1;
        };
        $lastCacheTtl = -1;
        delete $ttCache->{store}{'lfm_tracks_tt_lfm_user_month_500'};
        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'lastfm', tasteRange => 'month', tasteLevel => 'track' });
        $errPosts[0]->{ok}->(bless { _content => '{"error":10,"message":"Invalid API key"}' }, 'MockDzRes') if @errPosts;
        my $errCached = $ttCache->get('lfm_tracks_tt_lfm_user_month_500');
        ok(ref $errCached eq 'HASH' && scalar(keys %$errCached) == 0 && $lastCacheTtl == 600, 'API error JSON caches empty hashref with 600s short TTL');
        @errPosts = ();
        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'lastfm', tasteRange => 'month', tasteLevel => 'track' });
        is(scalar(@errPosts), 0, 'API error short-TTL cache stops 60s retry loop');

        $lastCacheTtl = -1;
        @eGets = ();
        delete $ttCache->{store}{'lb_artists_tt_lb_user_month_500'};
        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'listenbrainz', tasteRange => 'month', tasteLevel => 'artist' });
        $eGets[0]->{ok}->(bless { _content => 'not-valid-json' }, 'MockDzRes') if @eGets;
        my $badCached = $ttCache->get('lb_artists_tt_lb_user_month_500');
        ok(ref $badCached eq 'HASH' && scalar(keys %$badCached) == 0 && $lastCacheTtl == 600, 'malformed JSON caches empty hashref with 600s short TTL');

        $lastCacheTtl = -1;
        @eGets = ();
        delete $ttCache->{store}{'lb_artists_tt_lb_user_year_500'};
        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'listenbrainz', tasteRange => 'year', tasteLevel => 'artist' });
        $eGets[0]->{ok}->(bless { _content => '["unexpected","array"]' }, 'MockDzRes') if @eGets;
        my $arrCached = $ttCache->get('lb_artists_tt_lb_user_year_500');
        ok(ref $arrCached eq 'HASH' && scalar(keys %$arrCached) == 0 && $lastCacheTtl == 600, 'non-HASH JSON array caches empty hashref with 600s short TTL');
        @eGets = ();
        Plugins::OmniFlow::Plugin::_refreshTasteCacheIfNeeded({ tasteSource => 'listenbrainz', tasteRange => 'year', tasteLevel => 'artist' });
        is(scalar(@eGets), 0, 'non-HASH JSON short-TTL cache stops 60s retry loop');
    }

    # 4. MUT-P: _refreshTasteCacheForAllProfiles pairKey includes tasteLevel
    {
        my @pkGets;
        no warnings 'redefine';
        local *Slim::Networking::SimpleAsyncHTTP::new = sub {
            my ($class, $okCb, $errCb) = @_;
            return bless { ok => $okCb, err => $errCb }, $class;
        };
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            my ($self, $url) = @_;
            push @pkGets, $url;
            return 1;
        };
        local *Plugins::OmniFlow::Plugin::_getProfiles = sub {
            return [
                { id => 'p_art', tasteSource => 'listenbrainz', tasteRange => 'year', tasteLevel => 'artist' },
                { id => 'p_trk', tasteSource => 'listenbrainz', tasteRange => 'year', tasteLevel => 'track' },
            ];
        };
        delete $ttCache->{store}{'lb_artists_tt_lb_user_year_500'};
        delete $ttCache->{store}{'lb_tracks_tt_lb_user_year_1000'};
        Plugins::OmniFlow::Plugin::_refreshTasteCacheForAllProfiles();
        ok(scalar(grep { /\/artists\b/ } @pkGets) == 1 && scalar(grep { /\/recordings\b/ } @pkGets) == 1, 'pairKey includes tasteLevel so artist and track profiles both warm cache');
    }

    # 5. MUT-Q/R/S: integration tests proving all 3 call sites use _getTasteScore
    {
        $ttCache->set('lb_artists_tt_lb_user_all_time_500', { 'cs artist high' => 100, 'cs artist low' => 0 });
        $ttCache->set('lb_tracks_tt_lb_user_all_time_1000', { 'cs artist low::winning song' => 95 });

        my $csSeed = MockTrack->new(id => 9400, url => 'file:///music/CS/seed.flac', title => 'Seed', artist => 'Seed Act', album => 'S', genre => 'Rock', secs => 200);
        my $csA    = MockTrack->new(id => 9401, url => 'file:///music/CS/a.flac',    title => 'Boring Song',  artist => 'CS Artist High', album => 'A1', genre => 'Rock', secs => 200);
        my $csB    = MockTrack->new(id => 9402, url => 'file:///music/CS/b.flac',    title => 'Winning Song', artist => 'CS Artist Low',  album => 'B1', genre => 'Rock', secs => 200);
        local $main::TRACKS_BY_URL{$csSeed->url} = $csSeed;
        local $main::TRACKS_BY_URL{$csA->url}    = $csA;
        local $main::TRACKS_BY_URL{$csB->url}    = $csB;
        local $main::MOCK_PERSISTENT{$csA->url}  = { rating => 80 };
        local $main::MOCK_PERSISTENT{$csB->url}  = { rating => 80 };

        my $csClient = MockClient->new('cs_player');
        my $csProf = {
            %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()},
            minRating => 60,
            unratedMode => 'ratio',
            unratedRatioCount => 1,
            unratedRatioInterval => 10,
            trackRepeatDays => 0,
            dedupeSongVersions => 0,
            artistCooldown => 0,
            albumCooldown => 0,
            trackCooldown => 0,
            mixGenre => 0,
            excludeCompilations => 0,
            popularityMode => 'off',
            tasteSource => 'listenbrainz',
            tasteRange => 'all_time',
            tasteWeight => 80,
            tasteLevel => 'track',
        };
        my $newSkipStats = sub {
            return { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 };
        };

        # Integration: _evaluateCandidateTracks ranks Winning Song (track=95, artist=0) ahead of Boring Song (track=0, artist=100)
        my $stQ = {
            client => $csClient, profile => $csProf, libraryId => '', seeds => [$csSeed], seedUrlSet => { $csSeed->url => 1 },
            wanted => 1, selected => [], fallbackUnrated => [], seenUrls => {}, skipStats => $newSkipStats->(),
            unratedSlots => 0, elapsedMs => 0,
            tasteCached => 0, tasteChecked => 0, tasteHits => 0, dryRun => 1, dryRunHistory => [],
        };
        Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($stQ, $csSeed, [$csA, $csB], 'MusicIP');
        is($stQ->{selected}[0] ? $stQ->{selected}[0]->url : '', $csB->url, '_evaluateCandidateTracks ranks by track taste score in track mode');

        # Integration: _finalizeSelectionImpl fallbackUnrated picks Winning Song (track=95, artist=0) over Boring Song (track=0, artist=100)
        my $csUA = MockTrack->new(id => 9403, url => 'file:///music/CS/ua.flac', title => 'Boring Song',  artist => 'CS Artist High', album => 'A2', genre => 'Rock', secs => 200);
        my $csUB = MockTrack->new(id => 9404, url => 'file:///music/CS/ub.flac', title => 'Winning Song', artist => 'CS Artist Low',  album => 'B2', genre => 'Rock', secs => 200);
        local $main::TRACKS_BY_URL{$csUA->url} = $csUA;
        local $main::TRACKS_BY_URL{$csUB->url} = $csUB;
        my $stR = {
            client => $csClient, profile => $csProf, libraryId => '', seeds => [$csSeed], seedUrlSet => { $csSeed->url => 1 },
            wanted => 1, selected => [],
            fallbackUnrated => [
                { track => $csUA, acoustic => 50, pop => 0 },
                { track => $csUB, acoustic => 50, pop => 0 },
            ],
            seenUrls => {}, skipStats => $newSkipStats->(), cb => sub {},
        };
        Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($stR);
        is($stR->{selected}[0] ? $stR->{selected}[0]->url : '', $csUB->url, 'fallbackUnrated ranks by track taste score in track mode');

        # Integration: _finalizeSelectionImpl Library View fallback sortByTaste picks Winning Song (track=95, artist=0)
        no warnings 'redefine';
        local *Plugins::OmniFlow::Plugin::_getLibraryViewTrackUrls = sub { return [$csA->url, $csB->url]; };
        my $stS = {
            client => $csClient, profile => $csProf, libraryId => 'cs_view', libraryViewSize => 2,
            seeds => [$csSeed], seedUrlSet => { $csSeed->url => 1 },
            wanted => 1, selected => [], fallbackUnrated => [], seenUrls => {},
            skipStats => { %{$newSkipStats->()}, libraryView => 1 }, cb => sub {},
        };
        Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($stS);
        is($stS->{selected}[0] ? $stS->{selected}[0]->url : '', $csB->url, 'Library View fallback sortByTaste ranks by track taste score in track mode');
    }
}

# v1.2.9: Score breakdown, rejected examples, preview steering & Live DSTM Feed
{
    my $v9Cache = Slim::Utils::Cache->new('omniflow');
    local $main::PREFS{listenbrainzUsername} = 'v9_lb_user';
    local $main::PREFS{lastfmUsername}       = '';
    local $main::PREFS{lastfmApiKey}         = '';
    $v9Cache->set('lb_artists_v9_lb_user_all_time_500', { 'v9 artist high' => 100, 'v9 artist fb' => 88 });
    $v9Cache->set('lb_tracks_v9_lb_user_all_time_1000', { 'v9 artist hit::track hit' => 94 });

    my $v9Seed = MockTrack->new(id => 9600, url => 'file:///music/V9/seed.flac', title => 'V9 Seed', artist => 'V9 Seed Artist', album => 'S', genre => 'Rock', secs => 210);
    my $v9Hit  = MockTrack->new(id => 9601, url => 'file:///music/V9/hit.flac',  title => 'Track Hit', artist => 'V9 Artist Hit', album => 'H1', genre => 'Rock', secs => 210);
    my $v9Fb   = MockTrack->new(id => 9602, url => 'file:///music/V9/fb.flac',   title => 'Unmatched Song', artist => 'V9 Artist Fb', album => 'F1', genre => 'Rock', secs => 210);
    my $v9Client = MockClient->new('v9_player', 'Living Room');
    local @main::CLIENTS = ($v9Client);
    local $main::TRACKS_BY_URL{$v9Seed->url} = $v9Seed;
    local $main::TRACKS_BY_URL{$v9Hit->url}  = $v9Hit;
    local $main::TRACKS_BY_URL{$v9Fb->url}   = $v9Fb;

    # 1. _getTasteScoreDetails across track / both (hit + artist_fallback) / artist / off
    my $tdTrack = Plugins::OmniFlow::Plugin::_getTasteScoreDetails($v9Hit, { tasteSource => 'listenbrainz', tasteRange => 'all_time', tasteLevel => 'track' });
    is($tdTrack->{score}, 94, '_getTasteScoreDetails track mode returns track score');
    is($tdTrack->{basis}, 'track', '_getTasteScoreDetails track mode reports track basis');

    my $tdBothHit = Plugins::OmniFlow::Plugin::_getTasteScoreDetails($v9Hit, { tasteSource => 'listenbrainz', tasteRange => 'all_time', tasteLevel => 'both' });
    is($tdBothHit->{basis}, 'track', '_getTasteScoreDetails both mode reports track basis when track matches');

    my $tdBothFb = Plugins::OmniFlow::Plugin::_getTasteScoreDetails($v9Fb, { tasteSource => 'listenbrainz', tasteRange => 'all_time', tasteLevel => 'both' });
    is($tdBothFb->{score}, 88, '_getTasteScoreDetails both mode falls back to artist score');
    is($tdBothFb->{basis}, 'artist_fallback', '_getTasteScoreDetails both mode reports artist_fallback basis');

    my $tdArt = Plugins::OmniFlow::Plugin::_getTasteScoreDetails($v9Fb, { tasteSource => 'listenbrainz', tasteRange => 'all_time', tasteLevel => 'artist' });
    is($tdArt->{score}, 88, '_getTasteScoreDetails artist mode returns artist score');
    is($tdArt->{basis}, 'artist', '_getTasteScoreDetails artist mode reports artist basis');

    my $tdOff = Plugins::OmniFlow::Plugin::_getTasteScoreDetails($v9Hit, { tasteSource => 'off' });
    is($tdOff->{score}, 0, '_getTasteScoreDetails off mode returns 0');
    is($tdOff->{basis}, 'off', '_getTasteScoreDetails off mode reports off basis');

    # 2. _evaluateCandidateTracks populates scoreByUrl, rejectedSamples (capped <= 15), and roundRunnerUps (capped <= 5)
    my @v9Good;
    my @v9Low;
    for my $i (1 .. 7) {
        my $t = MockTrack->new(id => 9610 + $i, url => "file:///music/V9/good_$i.flac", title => "Good $i", artist => "GoodArtist $i", album => "GoodAlb $i", genre => 'Rock', secs => 200);
        $main::TRACKS_BY_URL{$t->url} = $t;
        $main::MOCK_PERSISTENT{$t->url} = { rating => 80 };
        push @v9Good, $t;
    }
    for my $i (1 .. 20) {
        my $t = MockTrack->new(id => 9630 + $i, url => "file:///music/V9/low_$i.flac", title => "Low $i", artist => "LowArtist $i", album => "LowAlb $i", genre => 'Rock', secs => 200);
        $main::TRACKS_BY_URL{$t->url} = $t;
        $main::MOCK_PERSISTENT{$t->url} = { rating => 20 };
        push @v9Low, $t;
    }

    my $v9Prof = {
        %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()},
        id                 => 'v9_prof',
        name               => 'V9 Profile',
        mixSource          => 'musicip',
        minRating          => 60,
        unratedMode        => 'exclude',
        trackRepeatDays    => 0,
        dedupeSongVersions => 0,
        artistCooldown     => 0,
        albumCooldown      => 0,
        trackCooldown      => 0,
        mixGenre           => 0,
        popularityMode     => 'off',
        tasteSource        => 'off',
        tasteWeight        => 25,
        tracksToAdd        => 1,
    };
    my $newV9Skips = sub {
        return { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0 };
    };
    my $stEval = {
        client => $v9Client, profile => $v9Prof, libraryId => '', seeds => [$v9Seed], seedUrlSet => { $v9Seed->url => 1 },
        wanted => 1, selected => [], fallbackUnrated => [], seenUrls => {}, skipStats => $newV9Skips->(),
        unratedSlots => 0, elapsedMs => 0,
        tasteCached => 0, tasteChecked => 0, tasteHits => 0, dryRun => 1, dryRunHistory => [],
    };
    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($stEval, $v9Seed, [ @v9Low, @v9Good ], 'MusicIP');
    is(scalar(@{$stEval->{selected}}), 1, 'v9 evaluate picks wanted=1 track');
    my $selU9 = $stEval->{selected}[0]->url;
    ok(ref $stEval->{scoreByUrl}{$selU9} eq 'HASH' && $stEval->{scoreByUrl}{$selU9}{route} eq 'rated', 'v9 scoreByUrl populates score breakdown and route');
    is(scalar(@{$stEval->{rejectedSamples}}), 15, 'v9 rejectedSamples capped at 15 unique items');
    is($stEval->{rejectedSamples}[0]{reason}, 'ratingLow', 'v9 rejectedSamples records rejection reason');
    Plugins::OmniFlow::Plugin::_pushRejectedSample($stEval, $v9Low[0], 'ratingLow', '20 < 60');
    is(scalar(@{$stEval->{rejectedSamples}}), 15, 'v9 _pushRejectedSample deduplicates identical samples');
    is(scalar(@{$stEval->{roundRunnerUps}}), 5, 'v9 roundRunnerUps capped at 5 alternatives');

    # 3. Dry-run steering: status altCount + rejectedSamples, replace, play updated list, exhaust alternatives, remove, 405 GET
    {
        my @lines = map {
            my $p = $_->url;
            $p =~ s{^file://}{};
            $p;
        } (@v9Low[0..1], @v9Good[0..3]);
        local $main::NEXT_HTTP_BODY = join("\n", @lines) . "\n";
        my $steerJob = Plugins::OmniFlow::Plugin::startProfileTestRun({
            profile     => $v9Prof,
            client      => $v9Client,
            artist      => 'V9 Seed Artist',
            title       => 'V9 Seed',
            targetCount => 1,
        });
        my $st0 = Plugins::OmniFlow::Plugin::getProfileTestStatus($steerJob);
        is($st0->{status}, 'done', 'steering dry-run finishes cleanly');
        is($st0->{foundCount}, 1, 'steering dry-run finds 1 target track');
        is($st0->{tracks}[0]{altCount}, 3, 'steering status exposes 3 runner-up alternatives');
        ok(ref $st0->{tracks}[0]{scoreInfo} eq 'HASH' && $st0->{tracks}[0]{scoreInfo}{route} eq 'rated', 'steering status exposes track scoreInfo');
        ok(scalar(@{$st0->{rejectedSamples}}) == 2, 'steering status exposes captured rejectedSamples');

        my $origUrl = $st0->{tracks}[0]{url} || '';
        my $rep1 = Plugins::OmniFlow::Plugin::mutateProfileTestRun({ jobId => $steerJob, action => 'replace', index => 0 });
        is($rep1->{status}, 'done', 'mutate replace succeeds');
        is($rep1->{lastAction}, 'replaced', 'mutate replace sets lastAction=replaced');
        ok(($rep1->{tracks}[0]{url} || '') ne $origUrl, 'mutate replace swaps to alternative track');
        is($rep1->{tracks}[0]{altCount}, 2, 'mutate replace decrements remaining altCount from 3 to 2');

        @main::EXECUTED_COMMANDS = ();
        my $playSteer = Plugins::OmniFlow::Plugin::playProfileTestRun({ jobId => $steerJob, player => $v9Client->id });
        is($playSteer->{status}, 'ok', 'playProfileTestRun plays steered preview list');
        ok(
            scalar(grep { $_->{cmd}[0] eq 'playlist' && $_->{cmd}[1] eq 'play' && $_->{cmd}[2] eq ($rep1->{tracks}[0]{url} || '') } @main::EXECUTED_COMMANDS) == 1,
            'playProfileTestRun queues replaced track URL instead of original'
        );

        Plugins::OmniFlow::Plugin::mutateProfileTestRun({ jobId => $steerJob, action => 'replace', index => 0 });
        Plugins::OmniFlow::Plugin::mutateProfileTestRun({ jobId => $steerJob, action => 'replace', index => 0 });
        my $repExhausted = Plugins::OmniFlow::Plugin::mutateProfileTestRun({ jobId => $steerJob, action => 'replace', index => 0 });
        is($repExhausted->{error}, 'no_alternative', 'mutate replace returns no_alternative when alternatives exhausted');

        my $rem = Plugins::OmniFlow::Plugin::mutateProfileTestRun({ jobId => $steerJob, action => 'remove', index => 0 });
        is($rem->{status}, 'done', 'mutate remove succeeds');
        is($rem->{lastAction}, 'removed', 'mutate remove sets lastAction=removed');
        is($rem->{foundCount}, 0, 'mutate remove splices row from preview tracks');

        my $mutGetRes = MockWebResponse->new;
        Plugins::OmniFlow::Plugin::_handleWebTestMutate($v9Client, { jobId => $steerJob, action => 'remove', index => 0 }, undef, MockHttpConn->new('GET'), $mutGetRes);
        is($mutGetRes->code, 405, '_handleWebTestMutate rejects GET with HTTP 405');
    }

    # 4. Live DSTM Feed (!dryRun) ring buffer cap (<= 10) + newest-first order + shutdownPlugin cleanup
    Plugins::OmniFlow::Plugin::shutdownPlugin();
    my $v9LiveProf = { %$v9Prof, unratedMode => 'ratio', unratedRatioCount => 1, unratedRatioInterval => 10 };
    for my $round (1 .. 12) {
        my $fbUnr = MockTrack->new(id => 9670 + $round, url => "file:///music/V9/fb_live_$round.flac", title => "LiveFB $round", artist => "LiveArtist $round", album => "LiveAlb $round", genre => 'Rock', secs => 200);
        local $main::TRACKS_BY_URL{$fbUnr->url} = $fbUnr;
        my $stLive = {
            client => $v9Client, profile => $v9LiveProf, libraryId => '', libraryViewSize => 0,
            seeds => [$v9Seed], seedUrlSet => { $v9Seed->url => 1 },
            attempt => 1, maxRetries => 1, elapsedMs => 5,
            wanted => 1, selected => [],
            fallbackUnrated => [ { track => $fbUnr, acoustic => 65, pop => 0 } ],
            seenUrls => {}, skipStats => $newV9Skips->(), cb => sub {},
        };
        Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($stLive);
    }
    my $feed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($v9Client->id);
    is($feed->{status}, 'ok', 'getLiveDstmFeed returns ok');
    is(scalar(@{$feed->{rounds}}), 10, 'getLiveDstmFeed caps history at 10 recent rounds');
    ok(@{$feed->{rounds}} >= 10 && ($feed->{rounds}[0]{seq} || 0) > ($feed->{rounds}[9]{seq} || 0), 'getLiveDstmFeed orders newest round first');
    is((@{$feed->{rounds}} && $feed->{rounds}[0]{selected}[0]{scoreInfo}{route}) || '', 'fallback_unrated', 'getLiveDstmFeed retains scoreInfo breakdown');

    Plugins::OmniFlow::Plugin::shutdownPlugin();
    my $clearedFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($v9Client->id);
    is(scalar(@{$clearedFeed->{rounds}}), 0, 'shutdownPlugin clears live DSTM feed history');

    # 5. Instant excludeFromProfile (exact track + Undo) + _handleWebProfileExclude + CSRF registration
    local $main::PREFS{defaultProfileId} = 'default';
    local $main::PREFS{excludedArtists} = '';
    local $main::PREFS{excludedTracks} = '';
    local $main::PREFS{profilesJson} = '[{"id":"default","name":"Default Flow","mixSource":"musicip","minRating":60,"unratedMode":"exclude","libraryViewMode":"all","excludedArtists":"","excludedTitleKeywords":"","excludedTracks":""},{"id":"focus","name":"Focus Flow","mixSource":"musicip","minRating":80,"unratedMode":"exclude","libraryViewMode":"all","excludedArtists":"","excludedTitleKeywords":"","excludedTracks":""}]';
    local $main::CLIENT_PREFS{$v9Client->id}{provider} = "PLUGIN_OMNIFLOW_PROFILE_focus";

    my $exPlayerFocus = Plugins::OmniFlow::Plugin::excludeFromProfile({ player => $v9Client->id, field => 'artist', value => 'The Beatles' });
    is($exPlayerFocus->{status}, 'ok', 'excludeFromProfile resolves player active DSTM profile');
    is($exPlayerFocus->{profileId}, 'focus', 'excludeFromProfile targets focus profile from player DSTM pref');
    is($exPlayerFocus->{added}, 1, 'excludeFromProfile marks new exclusion as added=1');
    ok($exPlayerFocus->{updatedValue} =~ /The Beatles/, 'excludeFromProfile updates excludedArtists');

    my $exDup = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'focus', field => 'artist', value => 'the beatles' });
    is($exDup->{added}, 0, 'excludeFromProfile deduplicates artist exclusions case-insensitively');

    my $exDefTitle = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'default', field => 'title', value => 'Remix' });
    is($exDefTitle->{status}, 'ok', 'excludeFromProfile updates title keyword exclusions on default profile');
    ok($exDefTitle->{updatedValue} =~ /Remix/, 'excludeFromProfile appends title keyword');

    my $exDefArtist = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'default', field => 'artist', value => 'Coldplay' });
    is($exDefArtist->{status}, 'ok', 'excludeFromProfile updates default profile artist exclusions');
    ok(($main::PREFS{excludedArtists} || '') =~ /Coldplay/, 'excludeFromProfile syncs legacy pref for default profile');

    my $exUndoArtist = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'default', field => 'artist', action => 'remove', value => 'coldplay' });
    is($exUndoArtist->{status}, 'ok', 'excludeFromProfile action=remove succeeds for artist');
    is($exUndoArtist->{removed}, 1, 'excludeFromProfile action=remove marks removed=1');
    is($main::PREFS{excludedArtists}, '', 'excludeFromProfile action=remove removes artist from default legacy pref');

    my $exTrack1 = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'default', field => 'track', value => 'Aerosmith - Something' });
    is($exTrack1->{status}, 'ok', 'excludeFromProfile field=track succeeds');
    is($exTrack1->{field}, 'excludedTracks', 'excludeFromProfile field=track maps to excludedTracks');
    is($exTrack1->{added}, 1, 'excludeFromProfile field=track sets added=1');

    my $exTrack2 = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'default', field => 'track', value => 'The Beatles - Hello, Goodbye' });
    is($exTrack2->{status}, 'ok', 'excludeFromProfile field=track handles commas safely via newlines');
    my $exTrackDup = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'default', field => 'track', value => 'Beatles - hello, goodbye' });
    is($exTrackDup->{added}, 0, 'excludeFromProfile field=track deduplicates normalized artist/title');

    my $tExactAero   = MockTrack->new(id => 9691, url => 'file:///music/V9/aero_something.flac', title => 'Something', artist => 'Aerosmith', album => 'Get a Grip', genre => 'Rock', secs => 200);
    my $tExactComma  = MockTrack->new(id => 9692, url => 'file:///music/V9/beatles_hello.flac', title => 'Hello, Goodbye', artist => 'The Beatles', album => 'Magical Mystery Tour', genre => 'Rock', secs => 200);
    my $tSubDaft     = MockTrack->new(id => 9693, url => 'file:///music/V9/daft_something_about.flac', title => 'Something About Us', artist => 'Daft Punk', album => 'Discovery', genre => 'Electronic', secs => 200);
    my $tOtherArt    = MockTrack->new(id => 9694, url => 'file:///music/V9/beatles_something.flac', title => 'Something', artist => 'The Beatles', album => 'Abbey Road', genre => 'Rock', secs => 200);
    my $tSameAlb     = MockTrack->new(id => 9695, url => 'file:///music/V9/other_alb_something.flac', title => 'Come Together', artist => 'Another Band', album => 'Something', genre => 'Rock', secs => 200);
    my $exactProf    = { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, excludedArtists => '', excludedTitleKeywords => '', excludedTracks => ($main::PREFS{excludedTracks} || '') };
    is(Plugins::OmniFlow::Plugin::_isExcludedTrack($tExactAero, $tExactAero->url, $exactProf), 1, '_isExcludedTrack blocks exact excludedTracks Artist - Title match');
    is(Plugins::OmniFlow::Plugin::_isExcludedTrack($tExactComma, $tExactComma->url, $exactProf), 1, '_isExcludedTrack blocks exact excludedTracks entry containing comma');
    is(Plugins::OmniFlow::Plugin::_isExcludedTrack($tSubDaft, $tSubDaft->url, $exactProf), 0, '_isExcludedTrack does NOT substring-block Something About Us');
    is(Plugins::OmniFlow::Plugin::_isExcludedTrack($tOtherArt, $tOtherArt->url, $exactProf), 0, '_isExcludedTrack does NOT block same title by different artist');
    is(Plugins::OmniFlow::Plugin::_isExcludedTrack($tSameAlb, $tSameAlb->url, $exactProf), 0, '_isExcludedTrack does NOT block unrelated track whose album is Something');

    my $tHyphenTitle = MockTrack->new(id => 9696, url => 'file:///music/V9/bowie_heroes_live.flac', title => 'Heroes - Live', artist => 'David Bowie', album => 'Stage', genre => 'Rock', secs => 240);
    my $tHyphenHalfA = MockTrack->new(id => 9697, url => 'file:///music/V9/bowie_heroes.flac', title => 'Heroes', artist => 'David Bowie', album => 'Heroes', genre => 'Rock', secs => 240);
    my $hyphenProf   = { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, excludedArtists => '', excludedTitleKeywords => '', excludedTracks => 'Heroes - Live' };
    is(Plugins::OmniFlow::Plugin::_isExcludedTrack($tHyphenTitle, $tHyphenTitle->url, $hyphenProf), 1, '_isExcludedTrack matches hyphenated title-only line when Artist - Title pair does not match');
    is(Plugins::OmniFlow::Plugin::_isExcludedTrack($tHyphenHalfA, $tHyphenHalfA->url, $hyphenProf), 0, '_isExcludedTrack does NOT match base title Heroes against Heroes - Live');

    my $exUndoTrack = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'default', field => 'track', action => 'remove', value => 'Aerosmith - Something' });
    is($exUndoTrack->{removed}, 1, 'excludeFromProfile action=remove removes exact track');
    ok(($main::PREFS{excludedTracks} || '') eq 'The Beatles - Hello, Goodbye', 'excludeFromProfile action=remove keeps remaining excludedTracks intact');

    my $exGetRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebProfileExclude($v9Client, { field => 'artist', value => 'Foo' }, undef, MockHttpConn->new('GET'), $exGetRes);
    is($exGetRes->code, 405, '_handleWebProfileExclude rejects GET with HTTP 405');

    my $exBadRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebProfileExclude($v9Client, { field => 'invalid', value => 'Foo' }, undef, MockHttpConn->new('POST'), $exBadRes);
    is($exBadRes->code, 400, '_handleWebProfileExclude rejects invalid field with HTTP 400');

    my $exBadActRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebProfileExclude($v9Client, { field => 'track', action => 'drop', value => 'A - B' }, undef, MockHttpConn->new('POST'), $exBadActRes);
    is($exBadActRes->code, 400, '_handleWebProfileExclude rejects invalid action with HTTP 400');

    local $OmniFlow::TestMocks::MOCK_WEBUI = 1;
    local @main::PROTECTED_URIS = ();
    local %main::REGISTERED_PAGES = ();
    Plugins::OmniFlow::Plugin->initPlugin();
    ok(scalar(grep { $_ =~ m{test/mutate\.json$} } @main::PROTECTED_URIS) > 0, 'initPlugin registers CSRF protection on test/mutate.json');
    ok(scalar(grep { $_ =~ m{live/feed\.json$} } @main::PROTECTED_URIS) > 0, 'initPlugin registers CSRF protection on live/feed.json');
    ok(scalar(grep { $_ =~ m{live/replace\.json$} } @main::PROTECTED_URIS) > 0, 'initPlugin registers CSRF protection on live/replace.json');
    ok(scalar(grep { $_ =~ m{profile/exclude\.json$} } @main::PROTECTED_URIS) > 0, 'initPlugin registers CSRF protection on profile/exclude.json');

    # 6. Top 5 candidates across fallback_unrated & library_view + replaceLiveDstmTrack (upcoming & current)
    Plugins::OmniFlow::Plugin::shutdownPlugin();
    my @fbPool;
    for my $i (1 .. 7) {
        my $t = MockTrack->new(id => 9710 + $i, url => "file:///music/V9/fb_top_$i.flac", title => "FBTop $i", artist => "FBArtist $i", album => "FBAlb $i", genre => 'Rock', secs => 200);
        $main::TRACKS_BY_URL{$t->url} = $t;
        push @fbPool, { track => $t, acoustic => 100 - ($i * 5), pop => 0 };
    }
    my $stTopFb = {
        client => $v9Client, profile => $v9LiveProf, libraryId => '', libraryViewSize => 0,
        seeds => [$v9Seed], seedUrlSet => { $v9Seed->url => 1 },
        attempt => 1, maxRetries => 1, elapsedMs => 5,
        wanted => 2, selected => [],
        fallbackUnrated => \@fbPool,
        seenUrls => {}, skipStats => $newV9Skips->(), cb => sub {},
    };
    Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($stTopFb);
    my $topFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($v9Client->id);
    my $topRound = $topFeed->{rounds}[0];
    is(scalar(@{$topRound->{selected}}), 2, 'fallbackUnrated selects wanted=2 live tracks');
    is(scalar(@{$topRound->{topCandidates}}), 5, 'fallbackUnrated live round populates Top 5 candidates');
    ok(
        ($topRound->{topCandidates}[0]{scoreInfo}{total} || 0) >= ($topRound->{topCandidates}[4]{scoreInfo}{total} || 0),
        'topCandidates are ordered by score descending'
    );
    is($topRound->{topCandidates}[0]{scoreInfo}{route}, 'fallback_unrated', 'fallbackUnrated runner-ups retain fallback_unrated route');

    # Swap 1st choice in upcoming playlist slot [seed, choice1, choice2]
    local $main::SYNC_PLAYLIST_ON_EXECUTE = 1;
    local $main::CURRENT_SONG = $v9Seed;
    local @main::PLAYLIST_ITEMS = ($v9Seed, $fbPool[0]->{track}, $fbPool[1]->{track});
    @main::EXECUTED_COMMANDS = ();
    my $cand0Url = $topRound->{topCandidates}[0]{url};
    my $old0Url  = $topRound->{selected}[0]{url};
    my $repLive = Plugins::OmniFlow::Plugin::replaceLiveDstmTrack({
        player       => $v9Client->id,
        seq          => $topRound->{seq},
        replaceIndex => 0,
        candidateUrl => $cand0Url,
    });
    is($repLive->{status}, 'ok', 'replaceLiveDstmTrack returns ok for upcoming queued track');
    is($repLive->{replaced}, 1, 'replaceLiveDstmTrack marks replaced=1');
    is($repLive->{rounds}[0]{selected}[0]{url}, $cand0Url, 'replaceLiveDstmTrack updates round selected[0] to candidate');
    is($main::PLAYLIST_ITEMS[1]->url, $cand0Url, 'replaceLiveDstmTrack replaces upcoming playlist slot in-place');
    is($main::PLAYLIST_ITEMS[2]->url, $fbPool[1]->{track}->url, 'replaceLiveDstmTrack preserves subsequent playlist items');
    ok(
        scalar(grep { $_->{url} eq $old0Url } @{$repLive->{rounds}[0]{topCandidates}}) == 1,
        'replaceLiveDstmTrack puts replaced track back into topCandidates'
    );
    ok(
        scalar(grep { $_->{cmd}[1] eq 'move' } @main::EXECUTED_COMMANDS) >= 1 &&
        scalar(grep { $_->{cmd}[1] eq 'delete' } @main::EXECUTED_COMMANDS) >= 1,
        'replaceLiveDstmTrack uses playlist add + move + delete without clearing queue'
    );

    # Swap when candidate slot is currently playing ($CURRENT_SONG eq replaced track)
    local $main::CURRENT_SONG = $main::PLAYLIST_ITEMS[1];
    my $cand1Url = $repLive->{rounds}[0]{topCandidates}[0]{url};
    my $repNow = Plugins::OmniFlow::Plugin::replaceLiveDstmTrack({
        player       => $v9Client->id,
        seq          => $topRound->{seq},
        replaceIndex => 0,
        candidateUrl => $cand1Url,
    });
    is($repNow->{status}, 'ok', 'replaceLiveDstmTrack supports replacing currently playing track');
    is($main::PLAYLIST_ITEMS[1]->url, $cand1Url, 'currently playing replacement occupies playlist slot cleanly');
    ok(
        scalar(grep { $_->{cmd}[1] eq 'index' } @main::EXECUTED_COMMANDS) >= 1,
        'currently playing replacement switches playback via playlist index'
    );

    # Error guards & HTTP checks for live/replace.json
    local @main::PLAYLIST_ITEMS = ($v9Seed);
    my $repMissing = Plugins::OmniFlow::Plugin::replaceLiveDstmTrack({
        player       => $v9Client->id,
        seq          => $topRound->{seq},
        replaceIndex => 0,
        candidateUrl => $repNow->{rounds}[0]{topCandidates}[0]{url},
    });
    is($repMissing->{error}, 'not_in_playlist', 'replaceLiveDstmTrack returns not_in_playlist when track already left queue');

    # Shuffle mode guard prevents playlist move/delete corruption (MUT-A)
    local @main::PLAYLIST_ITEMS = ($v9Seed, $main::TRACKS_BY_URL{$repNow->{rounds}[0]{selected}[0]{url}});
    local $main::MOCK_SHUFFLE_MODE = 1;
    @main::EXECUTED_COMMANDS = ();
    my $repShuffle = Plugins::OmniFlow::Plugin::replaceLiveDstmTrack({
        player       => $v9Client->id,
        seq          => $topRound->{seq},
        replaceIndex => 0,
        candidateUrl => $repNow->{rounds}[0]{topCandidates}[0]{url},
    });
    is($repShuffle->{status}, 'error', 'replaceLiveDstmTrack returns error when shuffle mode is active');
    is($repShuffle->{error}, 'shuffle_enabled', 'replaceLiveDstmTrack reports shuffle_enabled');
    is(scalar(@main::EXECUTED_COMMANDS), 0, 'replaceLiveDstmTrack executes zero playlist commands when shuffle is enabled');
    is(scalar(@main::PLAYLIST_ITEMS), 2, 'replaceLiveDstmTrack leaves playlist untouched when shuffle is enabled');

    my $liveRepShuffleErr = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebLiveReplace($v9Client, { seq => $topRound->{seq}, replaceIndex => 0, candidateUrl => $repNow->{rounds}[0]{topCandidates}[0]{url} }, undef, MockHttpConn->new('POST'), $liveRepShuffleErr);
    is($liveRepShuffleErr->code, 400, '_handleWebLiveReplace returns HTTP 400 when shuffle mode is enabled');
    local $main::MOCK_SHUFFLE_MODE = 0;

    my $liveRepGetRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebLiveReplace($v9Client, { seq => $topRound->{seq} }, undef, MockHttpConn->new('GET'), $liveRepGetRes);
    is($liveRepGetRes->code, 405, '_handleWebLiveReplace rejects GET with HTTP 405');

    my $liveRepPostErr = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebLiveReplace($v9Client, { seq => $topRound->{seq}, replaceIndex => 0, candidateUrl => 'file:///missing.flac' }, undef, MockHttpConn->new('POST'), $liveRepPostErr);
    is($liveRepPostErr->code, 400, '_handleWebLiveReplace returns HTTP 400 when candidate not found');
}

# v1.3.0: Quick controls outside Settings (Extras page, player menu, TrackInfo, CLI/Jive)
{
    local $main::PREFS{defaultProfileId} = 'default';
    local $main::PREFS{profilesJson} = '[{"id":"default","name":"Hit Mix","mixSource":"musicip","minRating":60,"unratedMode":"exclude","libraryViewMode":"all","tracksToAdd":2},{"id":"focus","name":"Focus Flow","mixSource":"musicip","minRating":80,"unratedMode":"exclude","libraryViewMode":"all","tracksToAdd":2}]';
    my $qcClient = MockClient->new('qc_player', 'Kitchen');
    local @main::CLIENTS = ($qcClient);
    local $main::CLIENT_PREFS{$qcClient->id}{provider} = '';
    local @main::SHOW_BRIEFLY = ();
    local @main::REGISTERED_HANDLERS = ();

    # 1. _getClientProfileState across disabled, profile token, and legacy token
    my $stOff = Plugins::OmniFlow::Plugin::_getClientProfileState($qcClient);
    is($stOff->{enabled}, 0, '_getClientProfileState reports enabled=0 when disabled');
    is($stOff->{activeProfileId}, '', '_getClientProfileState leaves activeProfileId empty when disabled');

    local $main::CLIENT_PREFS{$qcClient->id}{provider} = 'PLUGIN_OMNIFLOW_PROFILE_FOCUS';
    my $stFocus = Plugins::OmniFlow::Plugin::_getClientProfileState($qcClient);
    is($stFocus->{enabled}, 1, '_getClientProfileState detects active profile token');
    is($stFocus->{activeProfileId}, 'focus', '_getClientProfileState resolves active profile id');
    is($stFocus->{activeProfileName}, 'Focus Flow', '_getClientProfileState resolves active profile name');

    local $main::CLIENT_PREFS{$qcClient->id}{provider} = 'PLUGIN_OMNIFLOW_DSTM';
    my $stLegacy = Plugins::OmniFlow::Plugin::_getClientProfileState($qcClient);
    is($stLegacy->{enabled}, 1, '_getClientProfileState detects legacy DSTM token');
    is($stLegacy->{activeProfileId}, 'default', '_getClientProfileState maps legacy token to defaultProfileId');

    # 2. setPlayerProfile: valid switch, off, invalid
    my $swOk = Plugins::OmniFlow::Plugin::setPlayerProfile({ player => $qcClient->id, profileId => 'focus' });
    is($swOk->{status}, 'ok', 'setPlayerProfile switches to valid profile');
    is($swOk->{activeProfileId}, 'focus', 'setPlayerProfile returns activeProfileId=focus');
    is($main::CLIENT_PREFS{$qcClient->id}{provider}, 'PLUGIN_OMNIFLOW_PROFILE_FOCUS', 'setPlayerProfile updates player DSTM provider pref');
    ok(scalar(@main::SHOW_BRIEFLY) >= 1, 'setPlayerProfile triggers showBriefly notification');

    my $swOff = Plugins::OmniFlow::Plugin::setPlayerProfile({ player => $qcClient->id, profileId => 'off' });
    is($swOff->{status}, 'ok', 'setPlayerProfile supports off');
    is($swOff->{enabled}, 0, 'setPlayerProfile sets enabled=0 for off');
    is($main::CLIENT_PREFS{$qcClient->id}{provider}, 0, 'setPlayerProfile clears provider pref on off');

    my $swBad = Plugins::OmniFlow::Plugin::setPlayerProfile({ player => $qcClient->id, profileId => 'nonexistent' });
    is($swBad->{status}, 'error', 'setPlayerProfile rejects unknown profile id');
    is($swBad->{error}, 'profile_not_found', 'setPlayerProfile returns profile_not_found');

    # 3. getLiveDstmFeed exposes profiles & active player profile state
    Plugins::OmniFlow::Plugin::setPlayerProfile({ player => $qcClient->id, profileId => 'focus' });
    my $qcFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($qcClient->id);
    is($qcFeed->{activeProfileId}, 'focus', 'getLiveDstmFeed exposes activeProfileId');
    is($qcFeed->{activeProfileName}, 'Focus Flow', 'getLiveDstmFeed exposes activeProfileName');
    is($qcFeed->{dstmEnabled}, 1, 'getLiveDstmFeed exposes dstmEnabled=1');
    is(scalar(@{$qcFeed->{profiles}}), 2, 'getLiveDstmFeed exposes profiles list');

    # 4. startMixFromHere: non-local rejected, no seed rejected, by track_id, by url, from playing track
    my $qcSeed = MockTrack->new(id => 9801, url => 'file:///music/QC/seed.flac', title => 'QC Seed', artist => 'QC Artist', album => 'QC Alb', genre => 'Rock', secs => 200);
    my $qcCand1 = MockTrack->new(id => 9802, url => 'file:///music/QC/c1.flac', title => 'QC One', artist => 'QC Band 1', album => 'A1', genre => 'Rock', secs => 210);
    my $qcCand2 = MockTrack->new(id => 9803, url => 'file:///music/QC/c2.flac', title => 'QC Two', artist => 'QC Band 2', album => 'A2', genre => 'Rock', secs => 215);
    my $qcStream = MockTrack->new(id => 9804, url => 'http://radio.example/stream.mp3', title => 'Radio Stream', artist => 'FM', album => '', genre => 'Radio', secs => 0);
    local $main::TRACKS_BY_ID{9801} = $qcSeed;
    local $main::TRACKS_BY_URL{$qcSeed->url} = $qcSeed;
    local $main::TRACKS_BY_URL{$qcCand1->url} = $qcCand1;
    local $main::TRACKS_BY_URL{$qcCand2->url} = $qcCand2;
    local $main::TRACKS_BY_URL{$qcStream->url} = $qcStream;
    local $main::MOCK_PERSISTENT{$qcCand1->url} = { rating => 90 };
    local $main::MOCK_PERSISTENT{$qcCand2->url} = { rating => 90 };

    local $main::CURRENT_TRACK = undef;
    local $main::CURRENT_SONG = undef;
    my $mixNoSeed = Plugins::OmniFlow::Plugin::startMixFromHere({ player => $qcClient->id });
    is($mixNoSeed->{error}, 'no_seed', 'startMixFromHere returns no_seed when nothing is playing');

    my $mixStream = Plugins::OmniFlow::Plugin::startMixFromHere({ player => $qcClient->id, url => $qcStream->url });
    is($mixStream->{error}, 'non_local_track', 'startMixFromHere rejects remote stream URLs');

    local $main::CLIENT_PREFS{$qcClient->id}{provider} = 0;
    local $main::SYNC_PLAYLIST_ON_EXECUTE = 1;
    local $main::NEXT_HTTP_BODY = "/music/QC/c1.flac\n/music/QC/c2.flac\n";
    @main::EXECUTED_COMMANDS = ();
    my $mixById = Plugins::OmniFlow::Plugin::startMixFromHere({ player => $qcClient->id, track_id => 9801 });
    is($mixById->{status}, 'ok', 'startMixFromHere succeeds by track_id');
    is($mixById->{profileId}, 'default', 'startMixFromHere enables default profile when player had DSTM disabled');
    is($main::CLIENT_PREFS{$qcClient->id}{provider}, 'PLUGIN_OMNIFLOW_PROFILE_DEFAULT', 'startMixFromHere persists enabled profile pref');
    ok(scalar(grep { $_->{cmd}[0] eq 'playlist' && $_->{cmd}[1] eq 'clear' } @main::EXECUTED_COMMANDS) == 1, 'startMixFromHere clears playlist');
    ok(scalar(grep { $_->{cmd}[0] eq 'playlist' && $_->{cmd}[1] eq 'play' && $_->{cmd}[2] eq $qcSeed->url } @main::EXECUTED_COMMANDS) == 1, 'startMixFromHere plays seed track');
    ok(scalar(grep { $_->{cmd}[0] eq 'playlist' && $_->{cmd}[1] eq 'add' && $_->{cmd}[2] eq $qcCand1->url } @main::EXECUTED_COMMANDS) == 1, 'startMixFromHere appends DSTM result #1');
    ok(scalar(grep { $_->{cmd}[0] eq 'playlist' && $_->{cmd}[1] eq 'add' && $_->{cmd}[2] eq $qcCand2->url } @main::EXECUTED_COMMANDS) == 1, 'startMixFromHere appends DSTM result #2');

    local $main::CURRENT_TRACK = $qcSeed;
    @main::EXECUTED_COMMANDS = ();
    my $mixPlaying = Plugins::OmniFlow::Plugin::startMixFromHere({ player => $qcClient->id, profile_id => 'focus' });
    is($mixPlaying->{status}, 'ok', 'startMixFromHere falls back to currently playing track');
    is($mixPlaying->{profileId}, 'focus', 'startMixFromHere respects explicit profile_id override');

    # 5. TrackInfo menu provider (local link + jive nowPlaying, undef for stream)
    my $tiStream = Plugins::OmniFlow::Plugin::_trackInfoMixFromHere($qcClient, $qcStream->url, $qcStream);
    ok(!defined $tiStream, '_trackInfoMixFromHere hides item for non-local streams');

    my $tiLocal = Plugins::OmniFlow::Plugin::_trackInfoMixFromHere($qcClient, $qcSeed->url, $qcSeed);
    is($tiLocal->{type}, 'link', '_trackInfoMixFromHere returns link item for local track');
    is($tiLocal->{jive}{actions}{go}{nextWindow}, 'nowPlaying', '_trackInfoMixFromHere sets jive nextWindow=nowPlaying');
    is($tiLocal->{jive}{actions}{go}{cmd}[1], 'mixfromhere', '_trackInfoMixFromHere dispatches mixfromhere command');
    my $tiCbFeed;
    $tiLocal->{url}->($qcClient, sub { $tiCbFeed = $_[0]; });
    is($tiCbFeed->{type}, 'opml', '_trackInfoMixFromHere web callback returns OPML status feed');

    # 6. CLI/JSON-RPC handlers (_cliMenu, _cliProfiles, _cliSetProfile, _cliMixFromHere)
    my $makeReq = sub {
        my ($c, $params) = @_;
        my $r = { client => $c, params => ($params || {}), results => {}, loops => {}, status => '' };
        bless $r, 'MockCliReq';
        return $r;
    };
    {
        package MockCliReq;
        sub client            { return $_[0]->{client}; }
        sub getParam          { return $_[0]->{params}{$_[1]}; }
        sub addResult         { $_[0]->{results}{$_[1]} = $_[2]; }
        sub setResultLoopHash { my ($s, $l, $i, $h) = @_; $s->{loops}{$l}[$i] = $h; }
        sub setStatusDone     { $_[0]->{status} = 'done'; }
        sub setStatusBadParams   { $_[0]->{status} = 'bad_params'; }
        sub setStatusNeedsClient { $_[0]->{status} = 'needs_client'; }
    }
    my $rMenu = $makeReq->($qcClient);
    Plugins::OmniFlow::Plugin::_cliMenu($rMenu);
    is($rMenu->{status}, 'done', '_cliMenu completes cleanly');
    is($rMenu->{results}{count}, 3, '_cliMenu returns 3 actions (switch profile + mix from playing + live feed)');

    my $rProfs = $makeReq->($qcClient);
    Plugins::OmniFlow::Plugin::_cliProfiles($rProfs);
    is($rProfs->{status}, 'done', '_cliProfiles completes cleanly');
    is($rProfs->{results}{count}, 3, '_cliProfiles includes Off + 2 profiles');
    is($rProfs->{loops}{item_loop}[2]{radio}, 1, '_cliProfiles marks active profile with radio=1');

    my $rSet = $makeReq->($qcClient, { _profileId => 'default' });
    Plugins::OmniFlow::Plugin::_cliSetProfile($rSet);
    is($rSet->{status}, 'done', '_cliSetProfile completes cleanly');
    is($rSet->{results}{profileId}, 'default', '_cliSetProfile updates active profile');

    my $rSetBad = $makeReq->($qcClient, { _profileId => 'nope' });
    Plugins::OmniFlow::Plugin::_cliSetProfile($rSetBad);
    is($rSetBad->{status}, 'bad_params', '_cliSetProfile rejects invalid profile id');

    my $rMix = $makeReq->($qcClient, { track_id => 9801 });
    Plugins::OmniFlow::Plugin::_cliMixFromHere($rMix);
    is($rMix->{status}, 'done', '_cliMixFromHere completes cleanly');
    is($rMix->{results}{seedUrl}, $qcSeed->url, '_cliMixFromHere returns seedUrl');

    # 6b. Native Live DSTM menu for SqueezeCtrl / Jive / TrackInfo (Now Playing & Playlist)
    Plugins::OmniFlow::Plugin::shutdownPlugin();
    my $qcLiveClient = MockClient->new('qc_live_player', 'Study');
    local @main::CLIENTS = ($qcClient, $qcLiveClient);
    local $main::CLIENT_PREFS{$qcLiveClient->id}{provider} = '';
    my $rLiveEmpty = $makeReq->($qcLiveClient);
    Plugins::OmniFlow::Plugin::_cliLive($rLiveEmpty);
    is($rLiveEmpty->{status}, 'done', '_cliLive handles empty feed cleanly');
    is($rLiveEmpty->{results}{count}, 1, '_cliLive displays empty hint item when no rounds recorded');

    my $qcAlt = MockTrack->new(id => 9805, url => 'file:///music/QC/alt1.flac', title => 'QC Alt', artist => 'QC Alt Band', album => 'Alt', genre => 'Rock', secs => 205);
    my $qcAlt2 = MockTrack->new(id => 9806, url => 'file:///music/QC/alt2.flac', title => 'QC Alt 2', artist => 'QC Alt Band 2', album => 'Alt2', genre => 'Rock', secs => 212);
    local $main::TRACKS_BY_URL{$qcAlt->url} = $qcAlt;
    local $main::TRACKS_BY_URL{$qcAlt2->url} = $qcAlt2;
    local $main::MOCK_PERSISTENT{$qcAlt->url} = { rating => 85 };
    local $main::MOCK_PERSISTENT{$qcAlt2->url} = { rating => 80 };
    local $main::NEXT_HTTP_BODY = "/music/QC/c1.flac\n/music/QC/c2.flac\n/music/QC/alt1.flac\n/music/QC/alt2.flac\n";
    Plugins::OmniFlow::Plugin::startMixFromHere({ player => $qcLiveClient->id, track_id => 9801 });
    my $qcLiveFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($qcLiveClient->id);
    my $qcRound = $qcLiveFeed->{rounds}[0];
    ok($qcRound && defined $qcRound->{seq}, 'startMixFromHere populates native live feed round');
    my $qcSel0 = $qcRound->{selected}[0];
    my $qcCand0 = $qcRound->{topCandidates}[0];
    ok($qcCand0 && defined $qcCand0->{url}, 'startMixFromHere records Top 5 alternative candidate for native menu');

    my $rMenuCtx = $makeReq->($qcLiveClient, { track_url => $qcSel0->{url} });
    Plugins::OmniFlow::Plugin::_cliMenu($rMenuCtx);
    is($rMenuCtx->{results}{count}, 4, '_cliMenu adds matched track actions shortcut at top when opened from Now Playing/Playlist');
    is($rMenuCtx->{loops}{item_loop}[0]{actions}{go}{cmd}[1], 'trackactions', '_cliMenu context shortcut opens trackactions');
    is($rMenuCtx->{loops}{item_loop}[0]{actions}{go}{cmd}[2], "$qcRound->{seq}_0", '_cliMenu context shortcut uses compact positional token');
    ok(!exists $rMenuCtx->{loops}{item_loop}[0]{actions}{go}{params}, '_cliMenu context shortcut omits fragile params hash');

    my $rLive = $makeReq->($qcLiveClient);
    Plugins::OmniFlow::Plugin::_cliLive($rLive);
    is($rLive->{status}, 'done', '_cliLive lists recorded rounds');
    ok(($rLive->{loops}{item_loop}[0]{text} || '') =~ /MusicIP.*Seed:/, '_cliLive header mirrors Live DSTM Feed (source and seed)');
    is($rLive->{loops}{item_loop}[0]{actions}{go}{cmd}[1], 'liveround', '_cliLive opens liveround submenu');
    is($rLive->{loops}{item_loop}[0]{actions}{go}{cmd}[2], "$qcRound->{seq}", '_cliLive passes round seq as positional token');
    ok(!exists $rLive->{loops}{item_loop}[0]{actions}{go}{params}, '_cliLive omits fragile params hash');

    my $rRound = $makeReq->($qcLiveClient, { _token => "$qcRound->{seq}" });
    Plugins::OmniFlow::Plugin::_cliLiveRound($rRound);
    is($rRound->{status}, 'done', '_cliLiveRound completes cleanly with positional _token');
    ok($rRound->{results}{count} >= 2, '_cliLiveRound lists selected track(s) plus Top 5 section');
    is($rRound->{loops}{item_loop}[0]{actions}{go}{cmd}[2], "$qcRound->{seq}_0", '_cliLiveRound passes trackactions token');
    ok(!exists $rRound->{loops}{item_loop}[0]{actions}{go}{params}, '_cliLiveRound omits fragile params hash');
    ok(scalar(grep { ($_->{actions}{go}{cmd}[1] || '') eq 'top5' && ($_->{actions}{go}{cmd}[2] || '') eq "$qcRound->{seq}" } @{$rRound->{loops}{item_loop}}) == 1, '_cliLiveRound exposes grouped Top 5 section');

    my $rActs = $makeReq->($qcLiveClient, { _token => "$qcRound->{seq}_0" });
    Plugins::OmniFlow::Plugin::_cliTrackActions($rActs);
    is($rActs->{status}, 'done', '_cliTrackActions completes cleanly with positional _token');
    is($rActs->{results}{count}, 3, '_cliTrackActions stays clean with 3 grouped items (block artist, block track, Top 5)');
    ok(scalar(grep { ($_->{actions}{go}{cmd}[1] || '') eq 'exclude' && ($_->{actions}{go}{cmd}[2] || '') eq "$qcRound->{seq}_0_artist" && !exists $_->{actions}{go}{params} } @{$rActs->{loops}{item_loop}}) == 1, '_cliTrackActions exposes go-based Block artist token action without params hash');
    ok(scalar(grep { ($_->{actions}{go}{cmd}[1] || '') eq 'exclude' && ($_->{actions}{go}{cmd}[2] || '') eq "$qcRound->{seq}_0_track" && !exists $_->{actions}{go}{params} } @{$rActs->{loops}{item_loop}}) == 1, '_cliTrackActions exposes go-based Block track token action without params hash');
    ok(scalar(grep { ($_->{actions}{go}{cmd}[1] || '') eq 'top5' && ($_->{actions}{go}{cmd}[2] || '') eq "$qcRound->{seq}_0" && !exists $_->{actions}{go}{params} } @{$rActs->{loops}{item_loop}}) == 1, '_cliTrackActions opens grouped Top 5 submenu for this slot');

    my $rTopRound = $makeReq->($qcLiveClient, { _token => "$qcRound->{seq}" });
    Plugins::OmniFlow::Plugin::_cliTop5($rTopRound);
    is($rTopRound->{status}, 'done', '_cliTop5 completes cleanly for round-level token');
    if (scalar(@{$qcRound->{selected} || []}) > 1) {
        is($rTopRound->{loops}{item_loop}[0]{actions}{go}{cmd}[1], 'top5', '_cliTop5 asks which playlist slot to replace first when round has multiple tracks');
        is($rTopRound->{loops}{item_loop}[0]{actions}{go}{cmd}[2], "$qcRound->{seq}_0", '_cliTop5 slot picker routes to seq_idx token');
    }
    else {
        is($rTopRound->{loops}{item_loop}[0]{actions}{go}{cmd}[1], 'replace', '_cliTop5 jumps straight to replace when round has 1 track');
    }

    my $rTop = $makeReq->($qcLiveClient, { _token => "$qcRound->{seq}_0" });
    Plugins::OmniFlow::Plugin::_cliTop5($rTop);
    is($rTop->{status}, 'done', '_cliTop5 completes cleanly with seq_idx token');
    my $cand0Tok = Plugins::OmniFlow::Plugin::_shortUrlToken($qcCand0->{url});
    ok($cand0Tok =~ /^[0-9a-f]{8}$/, '_shortUrlToken returns 8-char hex ASCII token');
    is($cand0Tok, Plugins::OmniFlow::Plugin::_shortUrlToken($qcCand0->{url}), '_shortUrlToken is deterministic');
    ok(($rTop->{loops}{item_loop}[0]{text} || '') =~ /^1\. /, '_cliTop5 numbers candidates cleanly without repetitive prefix');
    ok(scalar(grep { ($_->{actions}{go}{cmd}[1] || '') eq 'replace' && ($_->{actions}{go}{cmd}[2] || '') eq ($qcRound->{seq} . "_0_$cand0Tok") && !exists $_->{actions}{go}{params} && !exists $_->{actions}{go}{nextWindow} } @{$rTop->{loops}{item_loop}}) == 1, '_cliTop5 exposes go-based replace token action without params/nextWindow');

    my $rExTok = $makeReq->($qcLiveClient, { _token => "$qcRound->{seq}_0_artist" });
    Plugins::OmniFlow::Plugin::_cliExclude($rExTok);
    is($rExTok->{status}, 'done', '_cliExclude completes cleanly via positional token');
    is($rExTok->{results}{count}, 1, '_cliExclude returns confirmation item_loop for Material Skin and SqueezeCtrl');

    my $rEx = $makeReq->($qcLiveClient, { field => 'artist', value => $qcSel0->{artist}, profile_id => $qcRound->{profileId} });
    Plugins::OmniFlow::Plugin::_cliExclude($rEx);
    is($rEx->{status}, 'done', '_cliExclude keeps legacy named params fallback');

    my $rRep = $makeReq->($qcLiveClient, { _token => ($qcRound->{seq} . "_0_$cand0Tok") });
    Plugins::OmniFlow::Plugin::_cliReplace($rRep);
    is($rRep->{status}, 'done', '_cliReplace swaps track via compact positional token');
    is($rRep->{results}{count}, 1, '_cliReplace returns confirmation item_loop for Material Skin and SqueezeCtrl');

    # Idempotent repeat of already-swapped token avoids candidate_not_found / Bad params! spam
    my $rRepAgain = $makeReq->($qcLiveClient, { _token => ($qcRound->{seq} . "_0_$cand0Tok") });
    Plugins::OmniFlow::Plugin::_cliReplace($rRepAgain);
    is($rRepAgain->{status}, 'done', '_cliReplace handles repeated/double-fired token cleanly');
    is($rRepAgain->{results}{alreadyReplaced}, 1, '_cliReplace marks repeated token as alreadyReplaced');

    my $rTrackMenu = $makeReq->($qcLiveClient, { _token => "$qcRound->{seq}_0" });
    Plugins::OmniFlow::Plugin::_cliTrackMenu($rTrackMenu);
    is($rTrackMenu->{status}, 'done', '_cliTrackMenu completes cleanly with positional _token');
    is($rTrackMenu->{loops}{item_loop}[0]{actions}{go}{cmd}[1], 'exclude', '_cliTrackMenu puts Block artist directly at top without redundant wrapper');
    ok(scalar(grep { ($_->{actions}{go}{cmd}[1] || '') eq 'top5' && ($_->{actions}{go}{cmd}[2] || '') eq "$qcRound->{seq}_0" } @{$rTrackMenu->{loops}{item_loop}}) == 1, '_cliTrackMenu puts grouped Top 5 submenu directly in track menu');

    # Material Skin style paging (_index=0, _quantity=25000) and URL-encoding tolerance
    my $rLivePaged = $makeReq->($qcLiveClient, { _index => 0, _quantity => 25000 });
    Plugins::OmniFlow::Plugin::_cliLive($rLivePaged);
    is($rLivePaged->{status}, 'done', '_cliLive accepts Material Skin _index/_quantity paging');
    is($rLivePaged->{results}{offset}, 0, '_cliLive returns offset=0 for full page');
    ok(Plugins::OmniFlow::Plugin::_urlsMatch('file:///music/I%27m%20Fine.flac', "file:///music/I'm Fine.flac"), '_urlsMatch matches percent-encoded and decoded URLs');
    ok(!Plugins::OmniFlow::Plugin::_urlsMatch('file:///music/a.flac', 'file:///music/b.flac'), '_urlsMatch rejects distinct URLs');
    my $qcAltUrl = $qcRound->{selected}[0]{url};
    my $rRoundSlice = $makeReq->($qcLiveClient, { _token => "$qcRound->{seq}", _index => 1, _quantity => 1 });
    Plugins::OmniFlow::Plugin::_cliLiveRound($rRoundSlice);
    is($rRoundSlice->{results}{offset}, 1, '_cliLiveRound honors _index offset');
    is(scalar(@{$rRoundSlice->{loops}{item_loop} || []}), ($qcRound->{selected}[1] ? 1 : 0), '_cliLiveRound slices item_loop by _quantity');

    # Runtime error (shuffle_enabled) should complete cleanly without JSON-RPC Bad params! spam
    local $main::MOCK_SHUFFLE_MODE = 1;
    my $rRepShuffle = $makeReq->($qcLiveClient, { seq => $qcRound->{seq}, replace_index => 0, candidate_url => $qcRound->{topCandidates}[0]{url} });
    Plugins::OmniFlow::Plugin::_cliReplace($rRepShuffle);
    is($rRepShuffle->{status}, 'done', '_cliReplace avoids Bad params! on runtime shuffle_enabled state');
    is($rRepShuffle->{results}{error}, 'shuffle_enabled', '_cliReplace reports shuffle_enabled in results');
    is($rRepShuffle->{results}{count}, 1, '_cliReplace returns readable message item on shuffle_enabled');
    local $main::MOCK_SHUFFLE_MODE = 0;

    my $rRepStale = $makeReq->($qcLiveClient, { _token => ($qcRound->{seq} . '_0_deadbeef') });
    Plugins::OmniFlow::Plugin::_cliReplace($rRepStale);
    is($rRepStale->{status}, 'done', '_cliReplace avoids Bad params! on stale candidate token');
    is($rRepStale->{results}{error}, 'candidate_not_found', '_cliReplace reports candidate_not_found on stale token');

    my $rRepBad = $makeReq->($qcLiveClient, { _token => '99999_0_deadbeef' });
    Plugins::OmniFlow::Plugin::_cliReplace($rRepBad);
    is($rRepBad->{status}, 'done', '_cliReplace avoids Bad params! on expired round token');
    is($rRepBad->{results}{error}, 'not_found', '_cliReplace reports not_found on expired round token');
    ok(defined $qcAltUrl, 'round selected[0] url remains defined after swap');

    my $tiLive = Plugins::OmniFlow::Plugin::_trackInfoLiveMenu($qcLiveClient, $qcAltUrl, $main::TRACKS_BY_URL{$qcAltUrl});
    is($tiLive->{type}, 'link', '_trackInfoLiveMenu returns link item');
    is($tiLive->{jive}{actions}{go}{cmd}[1], 'trackmenu', '_trackInfoLiveMenu opens trackmenu via positional token automatically');
    is($tiLive->{jive}{actions}{go}{cmd}[2], "$qcRound->{seq}_0", '_trackInfoLiveMenu passes seq_idx token without params hash');
    ok(!exists $tiLive->{jive}{actions}{go}{params}, '_trackInfoLiveMenu omits fragile params hash');
    my $tiLiveOpml;
    $tiLive->{url}->($qcLiveClient, sub { $tiLiveOpml = $_[0]; });
    is($tiLiveOpml->{type}, 'opml', '_trackInfoLiveMenu web callback returns OPML feed');
    ok(scalar(@{$tiLiveOpml->{items}}) >= 2, '_trackInfoLiveMenu OPML feed includes track block/alternative actions');

    # 7. Web endpoints: _handleWebProfileSwitch & _handleWebLiveMixFromHere
    my $swGet = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebProfileSwitch($qcClient, { profileId => 'focus' }, undef, MockHttpConn->new('GET'), $swGet);
    is($swGet->code, 405, '_handleWebProfileSwitch rejects GET with HTTP 405');

    my $swBadHttp = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebProfileSwitch($qcClient, { profileId => 'missing' }, undef, MockHttpConn->new('POST'), $swBadHttp);
    is($swBadHttp->code, 400, '_handleWebProfileSwitch returns HTTP 400 on invalid profile');

    my $swOkHttp = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebProfileSwitch($qcClient, { profileId => 'focus' }, undef, MockHttpConn->new('POST'), $swOkHttp);
    is($swOkHttp->code, 200, '_handleWebProfileSwitch returns HTTP 200 on valid POST');

    my $mixGet = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebLiveMixFromHere($qcClient, { track_id => 9801 }, undef, MockHttpConn->new('GET'), $mixGet);
    is($mixGet->code, 405, '_handleWebLiveMixFromHere rejects GET with HTTP 405');

    my $mixBadHttp = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebLiveMixFromHere($qcClient, { url => $qcStream->url }, undef, MockHttpConn->new('POST'), $mixBadHttp);
    is($mixBadHttp->code, 400, '_handleWebLiveMixFromHere returns HTTP 400 on non-local stream');

    my $mixOkHttp = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebLiveMixFromHere($qcClient, { track_id => 9801 }, undef, MockHttpConn->new('POST'), $mixOkHttp);
    is($mixOkHttp->code, 200, '_handleWebLiveMixFromHere returns HTTP 200 on valid POST');

    # 8. initPlugin registers Extras link, live.html, CSRF routes, CLI/Jive/TrackInfo
    local $OmniFlow::TestMocks::MOCK_WEBUI = 1;
    local @main::PROTECTED_URIS = ();
    local @main::PROTECTED_COMMANDS = ();
    local %main::REGISTERED_PAGES = ();
    local %main::PAGE_LINKS = ();
    local @main::DISPATCH_RULES = ();
    local @main::JIVE_MENUS = ();
    local %main::TRACKINFO_PROVIDERS = ();
    Plugins::OmniFlow::Plugin->initPlugin();
    is($main::PAGE_LINKS{plugins}{'PLUGIN_OMNIFLOW_LIVE_MENU'}, 'plugins/OmniFlow/live.html', 'initPlugin adds OmniFlow Live link under Extras (plugins)');
    is($main::PAGE_LINKS{icons}{'PLUGIN_OMNIFLOW_LIVE_MENU'}, 'plugins/OmniFlow/html/images/icon.svg', 'initPlugin registers self-contained Extras icon');
    ok(scalar(grep { $_ =~ m{live\\.html} } keys %main::REGISTERED_PAGES) > 0, 'initPlugin registers live.html web route');
    my $noClientReq = $makeReq->(undef);
    Plugins::OmniFlow::Plugin::_cliMenu($noClientReq);
    is($noClientReq->{status}, 'done', '_cliMenu handles missing client cleanly without hard error');
    is($noClientReq->{results}{status}, 'error', '_cliMenu emits status=error when no player connected');
    is($noClientReq->{results}{error}, 'no_player', '_cliMenu reports no_player when called without a client');
    is($noClientReq->{results}{count}, 1, '_cliMenu emits readable textarea notice when no player connected');
    is(Plugins::OmniFlow::Plugin::_trackLineEntryKey("The Beatles \x{2013} Help!"), Plugins::OmniFlow::Plugin::_trackLineEntryKey('Beatles - Help!'), '_trackLineEntryKey normalizes en-dash and leading The');
    is(Plugins::OmniFlow::Plugin::_trackLineEntryKey("The Beatles \x{2014} Help!"), Plugins::OmniFlow::Plugin::_trackLineEntryKey('Beatles - Help!'), '_trackLineEntryKey normalizes em-dash and leading The');
    {
        my $nonDefExcl = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'focus', field => 'track', value => 'Queen - Bohemian Rhapsody', action => 'add' });
        is($nonDefExcl->{status}, 'ok', 'excludeFromProfile adds excludedTracks to non-default profile');
        is($nonDefExcl->{added}, 1, 'excludeFromProfile marks non-default excludedTracks as added');
        my $prefWrites = 0;
        {
            no warnings 'redefine';
            my $origSet = \&MockPrefsObj::set;
            local *MockPrefsObj::set = sub { $prefWrites++; goto &$origSet; };
            my $dupExcl = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'focus', field => 'track', value => 'Queen - Bohemian Rhapsody', action => 'add' });
            is($dupExcl->{added}, 0, 'excludeFromProfile skips duplicate excludedTracks entry');
        }
        is($prefWrites, 0, 'excludeFromProfile does not rewrite prefs when unchanged');
        my $seedTracks = join("\n", map { "Artist $_ - Track $_" } 1 .. 500);
        my ($cappedOut, $cappedChg, $cappedErr) = Plugins::OmniFlow::Plugin::_appendLineExclusionToken($seedTracks, 'Overflow Artist - Overflow Track');
        is($cappedChg, 0, '_appendLineExclusionToken refuses entry past 500 cap');
        is($cappedErr, 'limit_reached', '_appendLineExclusionToken returns limit_reached at cap');
        my $seedTokens = join(', ', map { "Artist $_" } 1 .. 500);
        my ($tokOut, $tokChg, $tokErr) = Plugins::OmniFlow::Plugin::_appendExclusionToken($seedTokens, 'Overflow Artist');
        is($tokChg, 0, '_appendExclusionToken refuses entry past 500 cap');
        is($tokErr, 'limit_reached', '_appendExclusionToken returns limit_reached at cap');
        is($tokOut, $seedTokens, '_appendExclusionToken keeps existing value intact at cap');
        {
            local $main::PREFS{profilesJson} = '[{"id":"capprof","name":"Cap Profile","mixSource":"musicip","minRating":60,"unratedMode":"exclude","libraryViewMode":"all","excludedArtists":"' . $seedTokens . '","excludedTitleKeywords":"","excludedTracks":""}]';
            my $capRes = Plugins::OmniFlow::Plugin::excludeFromProfile({ profileId => 'capprof', field => 'artist', value => 'Overflow Artist', action => 'add' });
            is($capRes->{status}, 'error', 'excludeFromProfile returns error at token cap');
            is($capRes->{error}, 'limit_reached', 'excludeFromProfile propagates limit_reached at token cap');
        }
        my $shFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($qcLiveClient->id);
        is($shFeed->{shuffleEnabled}, 0, 'getLiveDstmFeed exposes shuffleEnabled=0 when shuffle off');
        local $main::MOCK_SHUFFLE_MODE = 1;
        my $shFeedOn = Plugins::OmniFlow::Plugin::getLiveDstmFeed($qcLiveClient->id);
        is($shFeedOn->{shuffleEnabled}, 1, 'getLiveDstmFeed exposes shuffleEnabled=1 when shuffle on');
    }
    {
        my @popped;
        no warnings 'redefine';
        local *Slim::Buttons::Common::popMode = sub { push @popped, $_[0]; };
        Plugins::OmniFlow::Plugin->setMode($qcLiveClient, 'pop');
        is(scalar(@popped), 1, 'setMode(pop) calls Slim::Buttons::Common::popMode once');
        is($popped[0], $qcLiveClient, 'setMode(pop) passes client to popMode');
    }
    {
        no warnings 'redefine';
        local *Slim::Player::Playlist::shuffle = sub { die 'shuffle read failure' };
        my $failSh = Plugins::OmniFlow::Plugin::replaceLiveDstmTrack({
            player       => $qcLiveClient->id,
            seq          => $qcRound->{seq},
            replaceIndex => 0,
            candidateUrl => $qcRound->{topCandidates}[0]{url},
        });
        is($failSh->{status}, 'error', 'replaceLiveDstmTrack fails closed when shuffle check throws');
        is($failSh->{error}, 'shuffle_check_failed', 'replaceLiveDstmTrack reports shuffle_check_failed on exception');
    }
    {
        my $ck = 'test_taste_backoff_ck';
        my $httpCalls = 0;
        no warnings 'redefine';
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            $httpCalls++;
            my ($self) = @_;
            $self->{ecb}->($self, '500 Boom');
        };
        Plugins::OmniFlow::Plugin::_fetchTasteEndpoint({
            key        => $ck,
            now        => 1000,
            label      => 'TestTaste',
            ttlSec     => 3600,
            url        => 'http://example.invalid/taste',
            parse      => sub { return {}; },
            formatDone => sub { return 'done'; },
        });
        is($httpCalls, 1, '_fetchTasteEndpoint invokes HTTP get on cold cache');
        my $cachedErr = Plugins::OmniFlow::Plugin::_cacheGet($ck);
        ok(ref $cachedErr eq 'HASH' && !keys %$cachedErr, '_fetchTasteEndpoint caches empty backoff hash on HTTP error');
        Plugins::OmniFlow::Plugin::_fetchTasteEndpoint({
            key        => $ck,
            now        => 1100,
            label      => 'TestTaste',
            ttlSec     => 3600,
            url        => 'http://example.invalid/taste',
            parse      => sub { return {}; },
            formatDone => sub { return 'done'; },
        });
        is($httpCalls, 1, '_fetchTasteEndpoint backs off without retrying HTTP after error');
    }
    {
        Plugins::OmniFlow::Plugin->shutdownPlugin();
        my $mkEvState = sub {
            my ($c) = @_;
            return {
                client          => $c,
                cb              => sub {},
                finalized       => 0,
                attempt         => 1,
                wanted          => 1,
                profile         => { id => 'default', name => 'Default Flow', mixSource => 'musicip', minRating => 60 },
                seeds           => [],
                selected        => [],
                roundRunnerUps  => [],
                rejectedSamples => [{ reason => 'ratingLow', title => 'Evict Test', artist => 'Artist' }],
                skipStats       => {
                    lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0,
                    excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0,
                    unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0,
                    genreCooldown => 0,
                },
            };
        };
        my @evClients = map { MockClient->new(sprintf('aa:bb:cc:00:00:%02x', $_)) } (1 .. 33);
        Plugins::OmniFlow::Plugin::_finalizeSelection($mkEvState->($evClients[0]));
        for my $i (1 .. 31) {
            Plugins::OmniFlow::Plugin::_finalizeSelection($mkEvState->($evClients[$i]));
        }
        my $touched = Plugins::OmniFlow::Plugin::getLiveDstmFeed($evClients[0]->id);
        is(scalar(@{$touched->{rounds}}), 1, 'getLiveDstmFeed returns oldest client before eviction');
        Plugins::OmniFlow::Plugin::_finalizeSelection($mkEvState->($evClients[32]));
        my $afterTouch = Plugins::OmniFlow::Plugin::getLiveDstmFeed($evClients[0]->id);
        is(scalar(@{$afterTouch->{rounds}}), 1, 'getLiveDstmFeed lastAccess touch protects client from LRU eviction');
        my $newestFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($evClients[32]->id);
        is(scalar(@{$newestFeed->{rounds}}), 1, 'LRU eviction retains newly added 33rd client');
        my $aliveCount = scalar(grep { scalar(@{Plugins::OmniFlow::Plugin::getLiveDstmFeed($_->id)->{rounds}}) > 0 } @evClients);
        is($aliveCount, 32, 'live feed evicts down to MAX_LIVE_FEED_CLIENTS (32)');

        # N-27: Lowest-id client pushed 33rd never self-evicts and oldest other client is evicted deterministically
        Plugins::OmniFlow::Plugin->shutdownPlugin();
        {
            my @tieClients = map { MockClient->new(sprintf('dd:ee:ff:00:00:%02x', $_)) } (1 .. 32);
            for my $i (0 .. 31) {
                Plugins::OmniFlow::Plugin::_finalizeSelection($mkEvState->($tieClients[$i]));
            }
            # Push 33rd client whose id is lexicographically LOWER than all existing clients ('00:...')
            my $lowCidClient = MockClient->new('00:00:00:00:00:01');
            Plugins::OmniFlow::Plugin::_finalizeSelection($mkEvState->($lowCidClient));
            my $lowFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($lowCidClient->id);
            is(scalar(@{$lowFeed->{rounds}}), 1, 'v1.4.0 N-27 eviction never self-evicts newly pushed lowest-id client');
            my $firstEvFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($tieClients[0]->id);
            is(scalar(@{$firstEvFeed->{rounds}}), 0, 'v1.4.0 N-27 eviction deterministically evicts oldest other client');
        }
        Plugins::OmniFlow::Plugin->shutdownPlugin();
    }
    ok(scalar(grep { $_ =~ m{profile/switch\.json$} } @main::PROTECTED_URIS) > 0, 'initPlugin registers CSRF protection on profile/switch.json');
    ok(scalar(grep { $_ =~ m{live/mixfromhere\.json$} } @main::PROTECTED_URIS) > 0, 'initPlugin registers CSRF protection on live/mixfromhere.json');
    ok(scalar(grep { $_ eq 'omniflow' } @main::PROTECTED_COMMANDS) == 1, 'initPlugin registers CSRF protectCommand for omniflow CLI commands');
    is(scalar(@main::DISPATCH_RULES), 12, 'initPlugin registers 12 CLI/JSON-RPC quick-control commands');
    my $badDispatch = 0;
    for my $rule (@main::DISPATCH_RULES) {
        my $spec = $rule->{spec};
        my $info = $rule->{info};
        if (ref($spec) ne 'ARRAY' || @$spec < 2 || ref($info) ne 'ARRAY' || @$info != 4 || $info->[0] != 0 || ref($info->[3]) ne 'CODE') {
            $badDispatch++;
            next;
        }
        for my $pi (2 .. $#$spec) {
            $badDispatch++ unless defined($spec->[$pi]) && $spec->[$pi] =~ /^_/;
        }
    }
    is($badDispatch, 0, 'all 11 addDispatch rules match LMS 4-element contract with needsClient=0');
    is(scalar(@main::JIVE_MENUS), 2, 'initPlugin registers Jive menu entries under extras and settings');
    ok(scalar(grep { $_->{node} eq 'extras' } @main::JIVE_MENUS) == 1, 'Jive menu registers extras node for SqueezeCtrl/Touch');
    ok(scalar(grep { $_->{node} eq 'settings' } @main::JIVE_MENUS) == 1, 'Jive menu keeps settings node');
    ok(exists $main::TRACKINFO_PROVIDERS{'omniflowMixFromHere'}, 'initPlugin registers TrackInfo MixFromHere provider');
    ok(exists $main::TRACKINFO_PROVIDERS{'omniflowLiveMenu'}, 'initPlugin registers TrackInfo LiveMenu provider for Now Playing/Playlist');
    is(Plugins::OmniFlow::Plugin->playerMenu(), 'PLUGINS', 'playerMenu returns PLUGINS for Classic SB Extras menu');

    # --- v1.4.0 Flow Exploration & Journey ---
    is(Plugins::OmniFlow::Plugin::_normalizeGenreKey('  Hip-Hop / Rap  '), 'hip hop / rap', 'v1.4.0 _normalizeGenreKey normalizes hyphens and spaces');
    my $parsedJ = Plugins::OmniFlow::Plugin::_parseGenreJourney('Rock|Indie, pop; Dance/House, rock|indie -> Hip-Hop|Rap');
    is(join(',', @$parsedJ), 'Rock|Indie,pop,Dance/House,Hip-Hop|Rap', 'v1.4.0 _parseGenreJourney preserves grouped | and / tokens, splits arrows, and deduplicates');
    my $altsJ = Plugins::OmniFlow::Plugin::_splitGenreStepAlternatives('Dance | House / Electronic | house');
    is(join(',', @$altsJ), 'Dance,House,Electronic', 'v1.4.0 _splitGenreStepAlternatives splits | and / and deduplicates');
    ok(Plugins::OmniFlow::Plugin::_matchesGenreToken('Alternative Rock', 'rock', 1), 'v1.4.0 _matchesGenreToken matches word-boundary subgenre');
    ok(Plugins::OmniFlow::Plugin::_matchesGenreToken('Hip Hop', 'Hip-Hop', 1), 'v1.4.0 _matchesGenreToken normalizes hyphen vs space');
    ok(Plugins::OmniFlow::Plugin::_matchesGenreToken('Rap', 'Hip-Hop', 1), 'v1.4.0 _matchesGenreToken matches genre family Hip-Hop <-> Rap');
    ok(Plugins::OmniFlow::Plugin::_matchesGenreToken('Electronic', 'Dance', 1), 'v1.4.0 _matchesGenreToken matches genre family Dance <-> Electronic');
    ok(!Plugins::OmniFlow::Plugin::_matchesGenreToken('Rap', 'Hip-Hop', 0), 'v1.4.0 _matchesGenreToken strict mode (genreFamilies=0) rejects Rap for Hip-Hop');
    ok(Plugins::OmniFlow::Plugin::_matchesGenreToken('House', 'Dance|House|Electronic', 0), 'v1.4.0 _matchesGenreToken matches grouped step alternative in strict mode');
    ok(!Plugins::OmniFlow::Plugin::_matchesGenreToken('Nebraska', 'ska', 1), 'v1.4.0 _matchesGenreToken uses word boundaries (ska != Nebraska)');
    ok(!Plugins::OmniFlow::Plugin::_matchesGenreToken('Lollipop', 'pop', 1), 'v1.4.0 _matchesGenreToken uses word boundaries (pop != Lollipop)');
    ok(!Plugins::OmniFlow::Plugin::_matchesGenreToken('Jazz', 'Rock', 1), 'v1.4.0 _matchesGenreToken rejects unrelated genre');
    ok(!Plugins::OmniFlow::Plugin::_matchesGenreToken('Rock', 'Synth-Pop', 1), 'v1.4.0 _matchesGenreToken prevents Rock from leaking into Synth-Pop via pop rock');
    ok(!Plugins::OmniFlow::Plugin::_matchesGenreToken('Pop', 'Synth-Pop', 1), 'v1.4.0 _matchesGenreToken keeps subgenre Synth-Pop focused without matching broad Pop');
    ok(Plugins::OmniFlow::Plugin::_matchesGenreToken('Synthpop', 'Synth-Pop', 1), 'v1.4.0 _matchesGenreToken matches Synthpop/Electropop peer for Synth-Pop');
    ok(!Plugins::OmniFlow::Plugin::_matchesGenreToken('Rock', 'Hard Rock', 1), 'v1.4.0 _matchesGenreToken keeps Hard Rock focused without matching generic Rock');
    ok(Plugins::OmniFlow::Plugin::_matchesGenreToken('Hard Rock', 'Rock', 1), 'v1.4.0 _matchesGenreToken allows broad Rock parent to match Hard Rock');
    ok(!Plugins::OmniFlow::Plugin::_matchesGenreToken('Rock', 'Pop', 1), 'v1.4.0 _matchesGenreToken prevents generic Rock from matching Pop');
    ok(!Plugins::OmniFlow::Plugin::_matchesGenreToken('Rock', 'Folk', 1), 'v1.4.0 _matchesGenreToken prevents generic Rock from matching Folk');

    my $jProf = { journeyMode => 'genre_journey', genreJourney => 'Rock, Pop, Dance', genreJourneySteps => 2, genreCooldown => 3, mixGenre => 0, genreFamilies => 1 };
    my ($tg0, $si0, $st0) = Plugins::OmniFlow::Plugin::_getJourneyTargetGenre($jProf, 0);
    is("$tg0:$si0/$st0", 'Rock:1/2', 'v1.4.0 genre journey step 0 targets Rock 1/2');
    my ($tg2, $si2, $st2) = Plugins::OmniFlow::Plugin::_getJourneyTargetGenre($jProf, 2);
    is("$tg2:$si2/$st2", 'Pop:1/2', 'v1.4.0 genre journey rotates to Pop at count=2');
    my ($tg6, $si6, $st6) = Plugins::OmniFlow::Plugin::_getJourneyTargetGenre($jProf, 6);
    is("$tg6:$si6/$st6", 'Rock:1/2', 'v1.4.0 genre journey wraps back to Rock at count=6');
    ok(!Plugins::OmniFlow::Plugin::_isGenreCooldownActive($jProf), 'v1.4.0 genreCooldown auto-pauses in genre_journey mode');
    ok(!Plugins::OmniFlow::Plugin::_isGenreCooldownActive({ genreCooldown => 2, mixGenre => 1, journeyMode => 'off' }), 'v1.4.0 genreCooldown auto-pauses when mixGenre is enabled');
    ok(Plugins::OmniFlow::Plugin::_isGenreCooldownActive({ genreCooldown => 2, mixGenre => 0, journeyMode => 'off' }), 'v1.4.0 genreCooldown activates normally');

    my $sjProf = { journeyMode => 'seed_jump', seedJumpInterval => 4 };
    ok(!Plugins::OmniFlow::Plugin::_isSeedJumpDue($sjProf, 0), 'v1.4.0 seed jump not due at count=0');
    ok(!Plugins::OmniFlow::Plugin::_isSeedJumpDue($sjProf, 3), 'v1.4.0 seed jump not due at count=3');
    ok(Plugins::OmniFlow::Plugin::_isSeedJumpDue($sjProf, 4), 'v1.4.0 seed jump due at count=4');

    my $gcClient = MockClient->new('cc:dd:ee:00:00:01');
    my $gcTrackRock = MockTrack->new(id => 9901, url => 'file:///music/v14/rock1.flac', title => 'Rock One', artist => 'RA', album => 'RAlb', genre => 'Rock', secs => 200);
    my $gcTrackRock2 = MockTrack->new(id => 9902, url => 'file:///music/v14/rock2.flac', title => 'Rock Two', artist => 'RB', album => 'RAlb2', genre => 'Rock', secs => 200);
    my $gcTrackPop = MockTrack->new(id => 9903, url => 'file:///music/v14/pop1.flac', title => 'Pop One', artist => 'PA', album => 'PAlb', genre => 'Pop', secs => 200);
    my $gcSnap = {
        combined => [{ url => $gcTrackRock->url, artist => 'ra', album => 'ralb', genre => 'rock', songKey => '' }],
        seen     => { $gcTrackRock->url => 1 },
        songKeys => {},
    };
    my $gcProf = { genreCooldown => 2, mixGenre => 0, journeyMode => 'off', trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, dedupeSongVersions => 0 };
    is(Plugins::OmniFlow::Plugin::_violatesCooldown($gcClient, $gcTrackRock2, [], $gcProf, $gcSnap, 0), 3, 'v1.4.0 _violatesCooldown returns 3 for genreCooldown');
    is(Plugins::OmniFlow::Plugin::_violatesCooldown($gcClient, $gcTrackRock2, [], $gcProf, $gcSnap, 1), 0, 'v1.4.0 _violatesCooldown ignores genreCooldown when fallback flag set');
    is(Plugins::OmniFlow::Plugin::_violatesCooldown($gcClient, $gcTrackPop, [], $gcProf, $gcSnap, 0), 0, 'v1.4.0 _violatesCooldown allows different genre');
    is(Plugins::OmniFlow::Plugin::_violatesCooldown($gcClient, $gcTrackRock2, [], { %$gcProf, mixGenre => 1 }, $gcSnap, 0), 0, 'v1.4.0 _violatesCooldown ignores genreCooldown when mixGenre=1');

    # Safe fallback in _evaluateCandidateTracks when genreCooldown blocks all candidates
    local $main::TRACKS_BY_URL{$gcTrackRock->url}  = $gcTrackRock;
    local $main::TRACKS_BY_URL{$gcTrackRock2->url} = $gcTrackRock2;
    local $main::TRACKS_BY_URL{$gcTrackPop->url}   = $gcTrackPop;
    local $main::MOCK_PERSISTENT{$gcTrackRock->url}  = { rating => 80 };
    local $main::MOCK_PERSISTENT{$gcTrackRock2->url} = { rating => 80 };
    local $main::MOCK_PERSISTENT{$gcTrackPop->url}   = { rating => 80 };
    my $fbState = {
        client => $gcClient,
        profile => { %$gcProf, id => 'default', name => 'GC', minRating => 60, unratedMode => 'exclude', mixSource => 'musicip', popularityMode => 'off', tasteSource => 'off', wanted => 1 },
        libraryId => '', seeds => [$gcTrackRock], seedUrlSet => { $gcTrackRock->url => 1 },
        wanted => 1, selected => [], fallbackUnrated => [], seenUrls => {},
        dryRun => 1, dryRunHistory => [{ url => $gcTrackRock->url, artist => 'ra', album => 'ralb', genre => 'rock', songKey => '' }],
        unratedSlots => 0, elapsedMs => 0, tasteCached => 0, tasteChecked => 0, tasteHits => 0,
        skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
    };
    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($fbState, $gcTrackRock, [$gcTrackRock2], 'MusicIP');
    is(scalar(@{$fbState->{selected}}), 1, 'v1.4.0 genreCooldown falls back instead of starving mix to 0 tracks');
    is($fbState->{skipStats}{genreCooldown}, 1, 'v1.4.0 genreCooldown records blocked attempt before fallback');

    # Drift rotation selects deeper candidate
    my $driftState = {
        client => $gcClient,
        profile => { %$gcProf, genreCooldown => 0, journeyMode => 'drift', driftStrength => 50, id => 'default', name => 'Drift', minRating => 60, unratedMode => 'exclude', mixSource => 'musicip', popularityMode => 'off', tasteSource => 'off' },
        libraryId => '', seeds => [$gcTrackRock], seedUrlSet => { $gcTrackRock->url => 1 },
        wanted => 1, selected => [], fallbackUnrated => [], seenUrls => {},
        dryRun => 1, dryRunHistory => [],
        unratedSlots => 0, elapsedMs => 0, tasteCached => 0, tasteChecked => 0, tasteHits => 0,
        skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
    };
    Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($driftState, $gcTrackRock, [$gcTrackRock2, $gcTrackPop], 'MusicIP');
    is(($driftState->{selected}[0] ? $driftState->{selected}[0]->url : ''), $gcTrackPop->url, 'v1.4.0 drift mode shifts selection deeper in candidate list');

    # Regression test: _findExplorationSeedTrack runs cleanly with exclusions, duration, and rating filters (no undefined subs)
    {
        my $seedShort = MockTrack->new(id => 9910, url => 'file:///music/v14/short_pop.flac', title => 'Short Pop', artist => 'PA', album => 'PAlb', genre => 'Pop', secs => 45);
        my $seedExcl  = MockTrack->new(id => 9911, url => 'file:///music/v14/Holiday/excl_pop.flac', title => 'Excl Pop', artist => 'PB', album => 'PAlb', genre => 'Pop', secs => 210);
        my $seedGood  = MockTrack->new(id => 9912, url => 'file:///music/v14/good_pop.flac', title => 'Good Pop', artist => 'PC', album => 'PAlb', genre => 'Pop', secs => 220);
        local $main::TRACKS_BY_URL{$seedShort->url} = $seedShort;
        local $main::TRACKS_BY_URL{$seedExcl->url}  = $seedExcl;
        local $main::TRACKS_BY_URL{$seedGood->url}  = $seedGood;
        local $main::MOCK_PERSISTENT{$seedShort->url} = { rating => 90 };
        local $main::MOCK_PERSISTENT{$seedExcl->url}  = { rating => 90 };
        local $main::MOCK_PERSISTENT{$seedGood->url}  = { rating => 85 };
        my $fakeSth = bless { rows => [ [$seedShort->url], [$seedExcl->url], [$seedGood->url] ], idx => 0 }, 'LocalSeedSth';
        {
            no warnings 'once';
            *LocalSeedSth::execute = sub { 1 };
            *LocalSeedSth::fetchrow_array = sub {
                my $s = shift;
                return () if $s->{idx} >= @{$s->{rows}};
                return @{$s->{rows}[$s->{idx}++]};
            };
            *LocalSeedSth::finish = sub { 1 };
        }
        my $fakeDbh = bless { sth => $fakeSth }, 'LocalSeedDbh';
        {
            no warnings 'once';
            *LocalSeedDbh::prepare_cached = sub { shift->{sth} };
            *LocalSeedDbh::selectall_arrayref = sub {
                my ($self, $sql, $attr, @urls) = @_;
                return [ map {
                    my $m = $main::MOCK_PERSISTENT{$_} || {};
                    [ $_, $m->{rating}, $m->{lastPlayed} || 0 ];
                } @urls ];
            };
        }
        no warnings 'redefine';
        local *Slim::Schema::dbh = sub { $fakeDbh };
        my $seedProf = {
            minRating => 60,
            unratedMode => 'exclude',
            minDurationSec => 90,
            maxDurationSec => 400,
            excludedPathPatterns => '/Holiday/',
        };
        my $foundSeed = Plugins::OmniFlow::Plugin::_findExplorationSeedTrack($seedProf, '', 'Pop', '', {});
        is(($foundSeed ? $foundSeed->url : ''), $seedGood->url, 'v1.4.0 _findExplorationSeedTrack skips short/excluded tracks and returns eligible target genre seed');

        # _findExplorationSeedTracks returns up to N target seeds for retry attempts
        my $seedGood2 = MockTrack->new(id => 9913, url => 'file:///music/v14/good_pop2.flac', title => 'Good Pop 2', artist => 'PD', album => 'PAlb2', genre => 'Pop', secs => 230);
        local $main::TRACKS_BY_URL{$seedGood2->url} = $seedGood2;
        local $main::MOCK_PERSISTENT{$seedGood2->url} = { rating => 85 };
        $fakeSth->{rows} = [ [$seedGood->url], [$seedGood2->url] ];
        $fakeSth->{idx} = 0;
        my $multiSeeds = Plugins::OmniFlow::Plugin::_findExplorationSeedTracks($seedProf, '', 'Pop', '', {}, 3);
        is(scalar(@$multiSeeds), 2, 'v1.4.0 _findExplorationSeedTracks returns multiple eligible target seeds for Journey retries');

        # Seed jump avoidGenre respects genreFamilies flag
        my $houseSeed = MockTrack->new(id => 99131, url => 'file:///music/v14/house_one.flac', title => 'House One', artist => 'HO', album => 'HAlb', genre => 'House', secs => 220);
        local $main::TRACKS_BY_URL{$houseSeed->url} = $houseSeed;
        local $main::MOCK_PERSISTENT{$houseSeed->url} = { rating => 85 };
        $fakeSth->{rows} = [ [$houseSeed->url] ];
        $fakeSth->{idx} = 0;
        my $jumpAvoidFam = Plugins::OmniFlow::Plugin::_findExplorationSeedTrack({ %$seedProf, genreFamilies => 1 }, '', '', 'Electronic', {});
        ok(!$jumpAvoidFam, 'v1.4.0 seed_jump avoidGenre skips House when jumping from Electronic with genreFamilies=1');
        $fakeSth->{idx} = 0;
        my $jumpAvoidStrict = Plugins::OmniFlow::Plugin::_findExplorationSeedTrack({ %$seedProf, genreFamilies => 0 }, '', '', 'Electronic', {});
        is(($jumpAvoidStrict ? $jumpAvoidStrict->url : ''), $houseSeed->url, 'v1.4.0 seed_jump avoidGenre allows House when jumping from Electronic with genreFamilies=0');

        # _finalizeSelectionImpl fallbackUnrated prioritizes journeyTarget first and falls back to rest when none match
        my $fbRock = MockTrack->new(id => 9914, url => 'file:///music/v14/unr_rock.flac', title => 'Unr Rock', artist => 'UR1', album => 'UAlb1', genre => 'Rock', secs => 200);
        my $fbDisco = MockTrack->new(id => 9915, url => 'file:///music/v14/unr_disco.flac', title => 'Unr Disco', artist => 'UD1', album => 'UAlb2', genre => 'Disco', secs => 200);
        local $main::TRACKS_BY_URL{$fbRock->url}  = $fbRock;
        local $main::TRACKS_BY_URL{$fbDisco->url} = $fbDisco;
        my $jFbState = {
            client          => MockClient->new('cc:dd:ee:00:00:99'),
            profile         => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'jfb', name => 'JFB', unratedMode => 'ratio', fallbackBehavior => 'retry_next_seed', journeyMode => 'genre_journey', genreJourney => 'Disco', genreFamilies => 1, tasteSource => 'off', popularityMode => 'off' },
            libraryId       => '',
            libraryViewSize => 0,
            seeds           => [],
            extraViewSeeds  => [],
            seedUrlSet      => {},
            attempt         => 1,
            maxRetries      => 1,
            wanted          => 1,
            unratedSlots    => 0,
            journeyTarget   => 'Disco',
            explorationNote => 'Journey: Disco (1/2)',
            selected        => [],
            fallbackUnrated => [
                { track => $fbRock, acoustic => 95, pop => 0 },
                { track => $fbDisco, acoustic => 60, pop => 0 },
            ],
            seenUrls        => {},
            elapsedMs       => 1,
            skipStats       => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
            cb              => sub {},
        };
        Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($jFbState);
        is(($jFbState->{selected}[0] ? $jFbState->{selected}[0]->url : ''), $fbDisco->url, 'v1.4.0 fallbackUnrated prioritizes journeyTarget (Disco) over higher-acoustic non-match (Rock)');

        my $jFbNoneState = {
            %$jFbState,
            selected        => [],
            journeyTarget   => 'Classical',
            fallbackUnrated => [ { track => $fbRock, acoustic => 95, pop => 0 } ],
            cb              => sub {},
        };
        Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($jFbNoneState);
        is(($jFbNoneState->{selected}[0] ? $jFbNoneState->{selected}[0]->url : ''), $fbRock->url, 'v1.4.0 fallbackUnrated safely falls back to existing candidate when no track matches journeyTarget');

        # _getLibraryGenresWithCounts returns sorted genre list with counts
        {
            my $gDbh = bless {}, 'LocalGenreDbh';
            {
                no warnings 'once';
                *LocalGenreDbh::selectall_arrayref = sub {
                    return [ ['Rock', 120], ['Electronic', 45], ['Hip-Hop', 18] ];
                };
            }
            local *Slim::Schema::dbh = sub { $gDbh };
            my $libGenres = Plugins::OmniFlow::Plugin::_getLibraryGenresWithCounts(60);
            is(scalar(@$libGenres), 3, 'v1.4.0 _getLibraryGenresWithCounts returns library genres');
            is("$libGenres->[0]{name}:$libGenres->[0]{count}", 'Rock:120', 'v1.4.0 _getLibraryGenresWithCounts preserves name and count');
        }

        # Deferred Journey retry behavior: Attempt 1 with only non-matching rated track defers it so Attempt 2 can pick target genre
        my $defSeed  = MockTrack->new(id => 9919, url => 'file:///music/v14/def_seed.flac', title => 'Def Seed', artist => 'DS', album => 'DSAlb', genre => 'Disco', secs => 200);
        my $defPop   = MockTrack->new(id => 9920, url => 'file:///music/v14/def_pop.flac', title => 'Def Pop', artist => 'DP', album => 'DPAlb', genre => 'Pop', secs => 200);
        my $defDisco = MockTrack->new(id => 9921, url => 'file:///music/v14/def_disco.flac', title => 'Def Disco', artist => 'DD', album => 'DDAlb', genre => 'Disco', secs => 200);
        my $defUnr   = MockTrack->new(id => 9922, url => 'file:///music/v14/def_unr.flac', title => 'Def Unr', artist => 'DU', album => 'DUAlb', genre => 'Pop', secs => 200);
        local $main::TRACKS_BY_URL{$defSeed->url}  = $defSeed;
        local $main::TRACKS_BY_URL{$defPop->url}   = $defPop;
        local $main::TRACKS_BY_URL{$defDisco->url} = $defDisco;
        local $main::TRACKS_BY_URL{$defUnr->url}   = $defUnr;
        local $main::MOCK_PERSISTENT{$defSeed->url}  = { rating => 90 };
        local $main::MOCK_PERSISTENT{$defPop->url}   = { rating => 90 };
        local $main::MOCK_PERSISTENT{$defDisco->url} = { rating => 80 };
        local $main::MOCK_PERSISTENT{$defUnr->url}   = {};

        my $defState = {
            client               => MockClient->new('cc:dd:ee:00:00:88'),
            profile              => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'jdef', name => 'JDef', minRating => 60, unratedMode => 'ratio', unratedRatioCount => 1, unratedRatioInterval => 10, fallbackBehavior => 'retry_next_seed', journeyMode => 'genre_journey', genreJourney => 'Disco', genreFamilies => 1, tasteSource => 'off', popularityMode => 'off', maxRetries => 2 },
            libraryId            => '',
            libraryViewSize      => 0,
            seeds                => [$defSeed],
            extraViewSeeds       => [],
            seedUrlSet           => { $defSeed->url => 1 },
            attempt              => 1,
            maxRetries           => 2,
            wanted               => 1,
            unratedSlots         => 0,
            journeyTarget        => 'Disco',
            explorationNote      => 'Journey: Disco (1/2)',
            selected             => [],
            fallbackJourneyRated => [],
            fallbackUnrated      => [],
            seenUrls             => {},
            elapsedMs            => 1,
            skipStats            => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
            cb                   => sub {},
        };
        {
            no warnings 'redefine';
            local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub { };
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($defState, $defSeed, [{ track => $defPop, url => $defPop->url, lmsPath => '/music/v14/def_pop.flac' }], 'MusicIP');
            is(scalar(@{$defState->{selected}}), 0, 'v1.4.0 Attempt 1 defers non-matching rated candidate when retries remain');
            is(scalar(@{$defState->{fallbackJourneyRated}}), 1, 'v1.4.0 deferred non-matching rated track queued in fallbackJourneyRated');

            # N-16: repeating the same deferred track across attempts does not duplicate fallbackJourneyRated
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($defState, $defSeed, [{ track => $defPop, url => $defPop->url, lmsPath => '/music/v14/def_pop.flac' }], 'MusicIP');
            is(scalar(@{$defState->{fallbackJourneyRated}}), 1, 'v1.4.0 N-16 fallbackJourneyRated deduplicates repeated candidate URLs across attempts');

            $defState->{attempt} = 2;
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($defState, $defSeed, [{ track => $defDisco, url => $defDisco->url, lmsPath => '/music/v14/def_disco.flac' }], 'MusicIP');
            is(($defState->{selected}[0] ? $defState->{selected}[0]->url : ''), $defDisco->url, 'v1.4.0 Attempt 2 accepts target-genre match (Disco) instead of Attempt 1 Pop track');
        }

        # When all retries yield 0 target-genre matches, _finalizeSelectionImpl falls back to deferred rated before unrated fallback
        my $defFbState = {
            %$defState,
            attempt              => 2,
            selected             => [],
            fallbackJourneyRated => [ { track => $defPop, rating => 90, scoreInfo => { acoustic => 80, taste => 0, tasteBasis => 'off', pop => 0, total => 80, route => 'rated' }, acoustic => 80, total => 80 } ],
            fallbackUnrated      => [ { track => $defUnr, acoustic => 95, pop => 0 } ],
            cb                   => sub {},
        };
        Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($defFbState);
        is(($defFbState->{selected}[0] ? $defFbState->{selected}[0]->url : ''), $defPop->url, 'v1.4.0 _finalizeSelectionImpl prefers deferred rated fallback over unrated fallback when retries find no genre match');

        # M30: Live DSTM Feed records explorationNote from finalized live round
        my $liveNotesClient = MockClient->new('cc:dd:ee:00:00:77');
        my $liveNoteState = {
            client               => $liveNotesClient,
            profile              => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'jlive', name => 'JLive', journeyMode => 'genre_journey', genreJourney => 'Disco, Pop', tasteSource => 'off', popularityMode => 'off' },
            libraryId            => '',
            libraryViewSize      => 0,
            seeds                => [$defSeed],
            extraViewSeeds       => [],
            seedUrlSet           => { $defSeed->url => 1 },
            attempt              => 1,
            maxRetries           => 1,
            wanted               => 1,
            unratedSlots         => 0,
            journeyTarget        => 'Disco',
            explorationNote      => 'Journey: Disco (1/2)',
            selected             => [$defDisco],
            fallbackJourneyRated => [],
            fallbackUnrated      => [],
            seenUrls             => {},
            elapsedMs            => 1,
            skipStats            => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
            cb                   => sub {},
        };
        Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($liveNoteState);
        my $liveNoteFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($liveNotesClient->id);
        is(($liveNoteFeed->{rounds}[0] ? $liveNoteFeed->{rounds}[0]{explorationNote} : ''), 'Journey: Disco (1/2)', 'v1.4.0 M30 getLiveDstmFeed preserves explorationNote');

        # N-12: ratio-fallback maps genreCooldown ($cd == 3) to genreCooldown (not cooldown) and relaxes safely
        my $cdDiscoHist = MockTrack->new(id => 9923, url => 'file:///music/v14/cd_disco_h.flac', title => 'CD Disco H', artist => 'CDH', album => 'CDAlb1', genre => 'Disco', secs => 200);
        my $cdDiscoUnr  = MockTrack->new(id => 9924, url => 'file:///music/v14/cd_disco_u.flac', title => 'CD Disco U', artist => 'CDU', album => 'CDAlb2', genre => 'Disco', secs => 200);
        local $main::TRACKS_BY_URL{$cdDiscoHist->url} = $cdDiscoHist;
        local $main::TRACKS_BY_URL{$cdDiscoUnr->url}  = $cdDiscoUnr;
        local $main::MOCK_PERSISTENT{$cdDiscoUnr->url} = {};
        my $cdRatioClient = MockClient->new('cc:dd:ee:00:00:66');
        my $cdRatioState = {
            client               => $cdRatioClient,
            profile              => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'cdratio', name => 'CDRatio', minRating => 60, unratedMode => 'ratio', trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, genreCooldown => 2, dedupeSongVersions => 0, mixGenre => 0, journeyMode => 'off', tasteSource => 'off', popularityMode => 'off' },
            libraryId            => '',
            libraryViewSize      => 0,
            seeds                => [$cdDiscoHist],
            extraViewSeeds       => [],
            seedUrlSet           => { $cdDiscoHist->url => 1 },
            attempt              => 1,
            maxRetries           => 1,
            wanted               => 1,
            unratedSlots         => 0,
            selected             => [],
            fallbackJourneyRated => [],
            fallbackUnrated      => [ { track => $cdDiscoUnr, acoustic => 80, pop => 0 } ],
            seenUrls             => {},
            elapsedMs            => 1,
            skipStats            => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
            cb                   => sub {},
        };
        local *Slim::Player::Playlist::playList = sub { [$cdDiscoHist] };
        Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($cdRatioState);
        is($cdRatioState->{skipStats}{genreCooldown}, 1, 'v1.4.0 N-12 ratio-fallback counts $cd==3 under genreCooldown');
        is($cdRatioState->{skipStats}{cooldown}, 0, 'v1.4.0 N-12 ratio-fallback does not miscount $cd==3 as cooldown');
        is(($cdRatioState->{selected}[0] ? $cdRatioState->{selected}[0]->url : ''), $cdDiscoUnr->url, 'v1.4.0 N-12 ratio-fallback relaxes genreCooldown safely when no other track remains');

        # M29 & N-12 LV-fallback: Library View fallback prioritizes journeyTarget and handles genreCooldown cleanly
        {
            my $lvRock  = MockTrack->new(id => 9925, url => 'file:///music/v14/lv_rock.flac', title => 'LV Rock', artist => 'LVR', album => 'LVAlb1', genre => 'Rock', secs => 200);
            my $lvDisco = MockTrack->new(id => 9926, url => 'file:///music/v14/lv_disco.flac', title => 'LV Disco', artist => 'LVD', album => 'LVAlb2', genre => 'Disco', secs => 200);
            local $main::TRACKS_BY_URL{$lvRock->url}  = $lvRock;
            local $main::TRACKS_BY_URL{$lvDisco->url} = $lvDisco;
            local $main::MOCK_PERSISTENT{$lvRock->url}  = { rating => 90 };
            local $main::MOCK_PERSISTENT{$lvDisco->url} = { rating => 80 };
            my $lvSth = bless { rows => [ [$lvRock->url], [$lvDisco->url] ], idx => 0 }, 'LvFbSth';
            {
                no warnings 'once';
                *LvFbSth::execute = sub { 1 };
                *LvFbSth::fetchrow_array = sub {
                    my $s = shift;
                    return () if $s->{idx} >= @{$s->{rows}};
                    return @{$s->{rows}[$s->{idx}++]};
                };
                *LvFbSth::finish = sub { 1 };
            }
            my $lvDbh = bless { sth => $lvSth }, 'LvFbDbh';
            {
                no warnings 'once';
                *LvFbDbh::prepare_cached = sub { shift->{sth} };
                *LvFbDbh::selectall_arrayref = sub {
                    my ($self, $sql, $attr, @urls) = @_;
                    return [ map {
                        my $m = $main::MOCK_PERSISTENT{$_} || {};
                        [ $_, $m->{rating}, $m->{lastPlayed} || 0 ];
                    } @urls ];
                };
            }
            local *Slim::Schema::dbh = sub { $lvDbh };
            my $lvClient = MockClient->new('cc:dd:ee:00:00:55');
            local *Slim::Player::Playlist::playList = sub { [] };
            my $lvState = {
                client               => $lvClient,
                profile              => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'jlv', name => 'JLV', minRating => 60, unratedMode => 'exclude', trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, genreCooldown => 0, journeyMode => 'genre_journey', genreJourney => 'Disco, Pop', genreFamilies => 1, tasteSource => 'off', popularityMode => 'off' },
                libraryId            => 'lib_v14',
                libraryViewSize      => 2,
                seeds                => [$defSeed],
                extraViewSeeds       => [],
                seedUrlSet           => { $defSeed->url => 1 },
                attempt              => 1,
                maxRetries           => 1,
                wanted               => 1,
                unratedSlots         => 0,
                journeyTarget        => 'Disco',
                explorationNote      => 'Journey: Disco (1/2)',
                selected             => [],
                fallbackJourneyRated => [],
                fallbackUnrated      => [],
                seenUrls             => {},
                elapsedMs            => 1,
                skipStats            => { lines => 0, dups => 0, notInDb => 0, libraryView => 2, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
                cb                   => sub {},
            };
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($lvState);
            is(($lvState->{selected}[0] ? $lvState->{selected}[0]->url : ''), $lvDisco->url, 'v1.4.0 M29 Library View fallback prioritizes journeyTarget (Disco) over Rock');

            # Check LV genreCooldown classification + relaxation
            $lvSth->{rows} = [ [$lvDisco->url] ];
            $lvSth->{idx} = 0;
            local *Slim::Player::Playlist::playList = sub { [$cdDiscoHist] };
            my $lvCdState = {
                %$lvState,
                profile   => { %{$lvState->{profile}}, journeyMode => 'off', genreCooldown => 2 },
                journeyTarget => '',
                selected  => [],
                skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 2, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
                cb        => sub {},
            };
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($lvCdState);
            is($lvCdState->{skipStats}{genreCooldown}, 1, 'v1.4.0 N-12 LV-fallback counts $cd==3 under genreCooldown');
            is($lvCdState->{skipStats}{cooldown}, 0, 'v1.4.0 N-12 LV-fallback does not miscount $cd==3 as cooldown');
            is(($lvCdState->{selected}[0] ? $lvCdState->{selected}[0]->url : ''), $lvDisco->url, 'v1.4.0 N-12 LV-fallback relaxes genreCooldown safely when view has no other genre');
        }

        # N-13 & N-18: multi-genre tracks via ResultSet->all match secondary genres in extraction, exclusions, seed search, splitByJourney, and cooldown history
        {
            my $multiTr = MockTrack->new(id => 9927, url => 'file:///music/v14/multi_rd.flac', title => 'Rock Disco', artist => 'MD', album => 'MAlb', genre => 'Rock', genres => ['Rock', 'Disco'], secs => 210);
            my $rs = $multiTr->genres;
            ok(ref($rs) eq 'MockGenreRS' && $rs->can('all') && !$rs->can('name'), 'v1.4.0 N-18 MockTrack->genres mimics DBIx::Class::ResultSet (requires ->all, no ->name)');
            ok(!eval { my $n = scalar(@$rs); 1 }, 'v1.4.0 N-18 ResultSet mock does not overload array dereference');
            my @extNames = Plugins::OmniFlow::Plugin::_getTrackGenreNames($multiTr);
            is(join(',', @extNames), 'Rock,Disco', 'v1.4.0 N-18 _getTrackGenreNames unpacks ResultSet->all to all genres');

            # M38: _isExcludedTrack honors secondary genre tags
            ok(Plugins::OmniFlow::Plugin::_isExcludedTrack($multiTr, '/music/v14/multi_rd.flac', { excludedGenres => 'Disco' }), 'v1.4.0 M38 _isExcludedTrack excludes multi-genre track via secondary tag Disco');
            ok(!Plugins::OmniFlow::Plugin::_isExcludedTrack($multiTr, '/music/v14/multi_rd.flac', { excludedGenres => 'Jazz' }), 'v1.4.0 M38 _isExcludedTrack allows multi-genre track when no tag matches excludedGenres');

            local $main::TRACKS_BY_URL{$multiTr->url} = $multiTr;
            local $main::MOCK_PERSISTENT{$multiTr->url} = { rating => 85 };
            $fakeSth->{rows} = [ [$multiTr->url] ];
            $fakeSth->{idx} = 0;
            my $mgSeed = Plugins::OmniFlow::Plugin::_findExplorationSeedTrack($seedProf, '', 'Disco', '', {});
            is(($mgSeed ? $mgSeed->url : ''), $multiTr->url, 'v1.4.0 N-13 _findExplorationSeedTrack accepts multi-genre track matching secondary tag Disco');
            $fakeSth->{idx} = 0;
            my $mgAvoid = Plugins::OmniFlow::Plugin::_findExplorationSeedTrack($seedProf, '', '', 'Disco', {});
            ok(!$mgAvoid, 'v1.4.0 N-13 seed_jump avoidGenre rejects multi-genre track carrying Disco as secondary tag');

            my $mgState = {
                %$defState,
                attempt              => 1,
                maxRetries           => 1,
                selected             => [],
                fallbackJourneyRated => [],
                cb                   => sub {},
            };
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($mgState, $defSeed, [
                { track => $defPop,  url => $defPop->url,  lmsPath => '/music/v14/def_pop.flac' },
                { track => $multiTr, url => $multiTr->url, lmsPath => '/music/v14/multi_rd.flac' },
            ], 'MusicIP');
            is(($mgState->{selected}[0] ? $mgState->{selected}[0]->url : ''), $multiTr->url, 'v1.4.0 N-13 splitByJourney selects multi-genre track matching secondary Disco tag ahead of Pop');

            # N-19 & M39: clientHistory preserves genres array from _finalizeSelectionImpl & replaceLiveDstmTrack for empty-playlist cooldown window
            my $histClient = MockClient->new('cc:dd:ee:00:00:33');
            local *Slim::Player::Playlist::playList = sub { [] };
            my $histState = {
                client               => $histClient,
                profile              => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'n19', name => 'N19', genreCooldown => 2, journeyMode => 'off', tasteSource => 'off', popularityMode => 'off' },
                libraryId            => '',
                libraryViewSize      => 0,
                seeds                => [],
                extraViewSeeds       => [],
                seedUrlSet           => {},
                attempt              => 1,
                maxRetries           => 1,
                wanted               => 1,
                unratedSlots         => 0,
                selected             => [$multiTr],
                fallbackJourneyRated => [],
                fallbackUnrated      => [],
                seenUrls             => {},
                elapsedMs            => 1,
                skipStats            => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
                cb                   => sub {},
            };
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($histState);
            my $histSnap = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($histClient, [], []);
            is(Plugins::OmniFlow::Plugin::_violatesCooldown($histClient, $defDisco, [], { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, genreCooldown => 2, trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, dedupeSongVersions => 0 }, $histSnap), 3, 'v1.4.0 M39 clientHistory genres blocks secondary Disco tag after track leaves playlist');

            # N-19 replaceLiveDstmTrack also writes genres array into clientHistory
            my $repOldTr = MockTrack->new(id => 9931, url => 'file:///music/v14/rep_old.flac', title => 'Rep Old', artist => 'RO', album => 'RAlb', genre => 'Pop', secs => 200);
            my $repMultiTr = MockTrack->new(id => 9932, url => 'file:///music/v14/rep_multi.flac', title => 'Rep Multi', artist => 'RM', album => 'RAlb2', genre => 'Jazz', genres => ['Jazz', 'Funk'], secs => 200);
            my $funkTr = MockTrack->new(id => 9933, url => 'file:///music/v14/funk_check.flac', title => 'Funk Check', artist => 'FC', album => 'FAlb', genre => 'Funk', secs => 200);
            my $repClient = MockClient->new('cc:dd:ee:00:00:22');
            local @main::CLIENTS = ($repClient);
            local $main::MOCK_PERSISTENT{$repOldTr->url}   = { rating => 80 };
            local $main::MOCK_PERSISTENT{$repMultiTr->url} = { rating => 85 };
            local $main::TRACKS_BY_URL{$repOldTr->url}   = $repOldTr;
            local $main::TRACKS_BY_URL{$repMultiTr->url} = $repMultiTr;
            local *Slim::Player::Playlist::playList = sub { [$repOldTr] };
            local *Slim::Player::Playlist::shuffle  = sub { 0 };
            my $repState = {
                %$histState,
                client   => $repClient,
                selected => [$repOldTr],
                roundRunnerUps => [ Plugins::OmniFlow::Plugin::_buildCandidateEntry($repMultiTr, { acoustic => 70, taste => 0, tasteBasis => 'off', pop => 0, total => 70, route => 'rated' }, 85) ],
                cb => sub {},
            };
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl($repState);
            my $repFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($repClient->id);
            my $repSeq  = ($repFeed->{rounds}[0] && defined $repFeed->{rounds}[0]{seq}) ? $repFeed->{rounds}[0]{seq} : -1;
            my $repRes = Plugins::OmniFlow::Plugin::replaceLiveDstmTrack({ player => $repClient->id, seq => $repSeq, replaceIndex => 0, candidateUrl => $repMultiTr->url });
            ok($repRes && $repRes->{status} eq 'ok', 'v1.4.0 N-19 replaceLiveDstmTrack succeeds in test fixture');
            local *Slim::Player::Playlist::playList = sub { [] };
            my $repSnap = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($repClient, [], []);
            is(Plugins::OmniFlow::Plugin::_violatesCooldown($repClient, $funkTr, [], { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, genreCooldown => 3, trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, dedupeSongVersions => 0 }, $repSnap), 3, 'v1.4.0 N-19 replaceLiveDstmTrack records secondary genre Funk in clientHistory cooldown window');

            # M40: dontStopTheMusic seed_jump skips track whose secondary genre matches current track
            my $sjClient = MockClient->new('cc:dd:ee:00:00:11');
            my $jazzTr = MockTrack->new(id => 9934, url => 'file:///music/v14/sj_jazz.flac', title => 'SJ Jazz', artist => 'SJJ', album => 'SJAlb', genre => 'Jazz', secs => 210);
            local $main::TRACKS_BY_URL{$jazzTr->url} = $jazzTr;
            local $main::MOCK_PERSISTENT{$jazzTr->url} = { rating => 85 };
            local $main::CURRENT_TRACK = $multiTr;
            local $main::CURRENT_SONG  = $multiTr;
            local *Slim::Player::Playlist::playList = sub { [$multiTr, $repOldTr] };
            # Advance $clientAddedCount{$sjClient->id} to 2 so seedJumpInterval => 2 triggers on next DSTM call
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl({
                %$histState,
                client   => $sjClient,
                selected => [$multiTr, $repOldTr],
                cb       => sub {},
            });
            local $main::CLIENT_PREFS{$sjClient->id}{activeProfileId} = 'sj_prof';
            my $sjPrefs = Slim::Utils::Prefs::preferences('plugin.omniflow');
            my $origSjProfiles = $sjPrefs->get('profilesJson');
            $sjPrefs->set('profilesJson', Plugins::OmniFlow::Plugin::to_json([{
                %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()},
                id               => 'sj_prof',
                name             => 'SJ Multi',
                journeyMode      => 'seed_jump',
                seedJumpInterval => 2,
                genreFamilies    => 0,
                mixSource        => 'musicip',
            }]));
            $fakeSth->{rows} = [ [$defDisco->url], [$jazzTr->url] ];
            $fakeSth->{idx}  = 0;
            my ($sjFirstSeed, $sjNote) = ('', '');
            {
                no warnings 'redefine';
                local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub {
                    my ($st) = @_;
                    $sjFirstSeed = ($st->{seeds} && $st->{seeds}[0]) ? $st->{seeds}[0]->url : '';
                    $sjNote = $st->{explorationNote} || '';
                    $st->{cb}->($sjClient, [$jazzTr->url]) if $st->{cb};
                };
                Plugins::OmniFlow::Plugin::dontStopTheMusic($sjClient, sub {});
            }
            is($sjFirstSeed, $jazzTr->url, 'v1.4.0 M40 dontStopTheMusic seed_jump avoids secondary genre Disco of playing track and jumps to Jazz');
            ok($sjNote =~ /^Seed jump: Jazz/, 'v1.4.0 N-21 seed_jump explorationNote displays target jump genre');
            $sjPrefs->set('profilesJson', $origSjProfiles);
        }

        # M28: dontStopTheMusic puts journey target seed first
        my $m28Client = MockClient->new('cc:dd:ee:00:00:44');
        my $rockPlaying = MockTrack->new(id => 9928, url => 'file:///music/v14/m28_rock.flac', title => 'M28 Rock', artist => 'M28R', album => 'M28Alb', genre => 'Rock', secs => 210);
        {
            $fakeSth->{rows} = [ [$defDisco->url] ];
            $fakeSth->{idx} = 0;
            local $main::TRACKS_BY_URL{$rockPlaying->url} = $rockPlaying;
            local *Slim::Player::Playlist::playList = sub { [$rockPlaying] };
            local $main::CLIENT_PREFS{$m28Client->id}{activeProfileId} = 'm28_prof';
            my $prefs = Slim::Utils::Prefs::preferences('plugin.omniflow');
            my $origProfilesJson = $prefs->get('profilesJson');
            my $m28ProfilesJson = Plugins::OmniFlow::Plugin::to_json([{
                %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()},
                id                => 'm28_prof',
                name              => 'M28 Journey',
                journeyMode       => 'genre_journey',
                genreJourney      => 'Disco, Pop',
                genreJourneySteps => 2,
                genreFamilies     => 1,
                mixSource         => 'musicip',
            }]);
            $prefs->set('profilesJson', $m28ProfilesJson);
            my $capturedFirstSeedUrl = '';
            local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub {
                my ($st) = @_;
                $capturedFirstSeedUrl = ($st->{seeds} && $st->{seeds}[0]) ? $st->{seeds}[0]->url : '';
                $st->{cb}->($m28Client, [$defDisco->url]) if $st->{cb};
            };
            my @dstmOut;
            Plugins::OmniFlow::Plugin::dontStopTheMusic($m28Client, sub { my ($c, $u) = @_; @dstmOut = @{$u || []}; });
            is($capturedFirstSeedUrl, $defDisco->url, 'v1.4.0 M28 dontStopTheMusic places Genre Journey target seed (Disco) first in seed list');
            $prefs->set('profilesJson', $origProfilesJson);
        }

        # N-14 & M36: startProfileTestRun in genre_journey mode selects target-genre seed and records journeyTarget & explorationNote
        {
            my $n14Disco2 = MockTrack->new(id => 9929, url => 'file:///music/v14/n14_disco2.flac', title => 'N14 Disco 2', artist => 'N14D', album => 'N14Alb', genre => 'Disco', secs => 210);
            local $main::TRACKS_BY_URL{$rockPlaying->url} = $rockPlaying;
            local $main::TRACKS_BY_URL{$n14Disco2->url} = $n14Disco2;
            local $main::MOCK_PERSISTENT{$n14Disco2->url} = { rating => 85 };
            $fakeSth->{rows} = [ [$defDisco->url] ];
            $fakeSth->{idx} = 0;
            local *Plugins::OmniFlow::Plugin::_getFrequentSeedTracks = sub { [$rockPlaying] };
            local $main::NEXT_HTTP_BODY = "/music/v14/n14_disco2.flac\n";
            my $tpJobId = Plugins::OmniFlow::Plugin::startProfileTestRun({
                profile     => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'n14', name => 'N14', journeyMode => 'genre_journey', genreJourney => 'Disco, Pop', genreJourneySteps => 2, genreFamilies => 1, minRating => 60, unratedMode => 'exclude', mixSource => 'musicip', tasteSource => 'off', popularityMode => 'off' },
                client      => $m28Client,
                targetCount => 1,
                maxRounds   => 2,
                deterministicSeed => 1,
            });
            my $tpStatus = Plugins::OmniFlow::Plugin::getProfileTestStatus($tpJobId);
            is($tpStatus->{status}, 'done', 'v1.4.0 N-14 Test Profile finishes cleanly in genre_journey mode');
            is(($tpStatus->{tracks}[0] ? $tpStatus->{tracks}[0]{url} : ''), $n14Disco2->url, 'v1.4.0 N-14 Test Profile produces target-genre track from Genre Journey seed');
            is($tpStatus->{journeyTarget}, 'Disco', 'v1.4.0 M36 dry-run status exposes computed journeyTarget');
            is($tpStatus->{explorationNote}, 'Journey: Disco (1/2)', 'v1.4.0 M36 dry-run status exposes computed explorationNote');
            is(($tpStatus->{tracks}[0] ? $tpStatus->{tracks}[0]{explorationNote} : ''), 'Journey: Disco (1/2)', 'v1.4.0 M36 dry-run track entry preserves explorationNote');
        }

        # N-17: missing dbh returns defined arrayref [] (never undef) from _findExplorationSeedTracks and _getLibraryGenresWithCounts
        {
            local *Slim::Schema::dbh = sub { undef };
            my $undefSeeds = Plugins::OmniFlow::Plugin::_findExplorationSeedTracks($seedProf, '', 'Disco', '', {});
            my $undefGenres = Plugins::OmniFlow::Plugin::_getLibraryGenresWithCounts(10);
            ok(ref($undefSeeds) eq 'ARRAY' && scalar(@$undefSeeds) == 0, 'v1.4.0 N-17 _findExplorationSeedTracks returns [] when dbh is undef');
            ok(ref($undefGenres) eq 'ARRAY' && scalar(@$undefGenres) == 0, 'v1.4.0 N-17 _getLibraryGenresWithCounts returns [] when dbh is undef');
        }

        # N-23 & M49: _getTrackGenreNames handles unblessed ARRAY ref safely alongside ResultSet->all
        {
            {
                package LocalArrTrack;
                sub new { my ($c, $raw) = @_; bless { raw => $raw }, $c }
                sub genres { return $_[0]->{raw}; }
                sub genre  { return undef; }
            }
            my $arrTr = LocalArrTrack->new([ MockGenre->new('Funk'), 'Soul' ]);
            my @arrNames = Plugins::OmniFlow::Plugin::_getTrackGenreNames($arrTr);
            is(join(',', @arrNames), 'Funk,Soul', 'v1.4.0 M49 N-23 _getTrackGenreNames handles unblessed ARRAY ref without dying');
        }

        # M47: seed_jump with multi-genre jumpSeed records all genres in explorationNote
        {
            my $sjMultiClient = MockClient->new('cc:dd:ee:00:00:a1');
            my $sjPlaying = MockTrack->new(id => 9940, url => 'file:///music/v14/sj_play_m47.flac', title => 'M47 Play', artist => 'M47P', album => 'M47A', genre => 'Pop', secs => 200);
            my $sjJumpMulti = MockTrack->new(id => 9941, url => 'file:///music/v14/sj_jump_m47.flac', title => 'M47 Jump', artist => 'M47J', album => 'M47B', genre => 'Rock', genres => ['Rock', 'Disco'], secs => 200);
            local $main::TRACKS_BY_URL{$sjPlaying->url}   = $sjPlaying;
            local $main::TRACKS_BY_URL{$sjJumpMulti->url} = $sjJumpMulti;
            local $main::MOCK_PERSISTENT{$sjJumpMulti->url} = { rating => 85 };
            local *Slim::Player::Playlist::playList = sub { [$sjPlaying] };
            local $main::CURRENT_TRACK = $sjPlaying;
            local $main::CURRENT_SONG  = $sjPlaying;
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl({
                client   => $sjMultiClient,
                profile  => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'm47_init', name => 'M47I', genreCooldown => 0, tasteSource => 'off', popularityMode => 'off' },
                attempt  => 1,
                wanted   => 2,
                selected => [$sjPlaying, $sjPlaying],
                skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
                cb       => sub {},
            });
            local $main::CLIENT_PREFS{$sjMultiClient->id}{activeProfileId} = 'm47_prof';
            my $prefs = Slim::Utils::Prefs::preferences('plugin.omniflow');
            my $origJson = $prefs->get('profilesJson');
            $prefs->set('profilesJson', Plugins::OmniFlow::Plugin::to_json([{
                %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()},
                id => 'm47_prof', name => 'M47', journeyMode => 'seed_jump', seedJumpInterval => 2, trackRepeatDays => 0, artistCooldown => 0, albumCooldown => 0, trackCooldown => 0, genreCooldown => 0, mixSource => 'musicip',
            }]));
            $fakeSth->{rows} = [ [$sjJumpMulti->url] ];
            $fakeSth->{idx}  = 0;
            my $m47Note = '';
            {
                no warnings 'redefine';
                local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub {
                    my ($st) = @_;
                    $m47Note = $st->{explorationNote} || '';
                    $st->{cb}->($sjMultiClient, [$sjJumpMulti->url]) if $st->{cb};
                };
                Plugins::OmniFlow::Plugin::dontStopTheMusic($sjMultiClient, sub {});
            }
            is($m47Note, 'Seed jump: Rock, Disco', 'v1.4.0 M47 seed_jump explorationNote lists all genres of multi-genre jumpSeed');
            $prefs->set('profilesJson', $origJson);
        }

        # M48: replaceLiveDstmTrack uses Slim::Schema->objectForUrl fallback when candidate omits genres & genre
        {
            my $m48Old = MockTrack->new(id => 9942, url => 'file:///music/v14/m48_old.flac', title => 'M48 Old', artist => 'M48A', album => 'M48A1', genre => 'Pop', secs => 200);
            my $m48Cand = MockTrack->new(id => 9943, url => 'file:///music/v14/m48_cand.flac', title => 'M48 Cand', artist => 'M48B', album => 'M48B1', genre => 'Jazz', genres => ['Jazz', 'Afrobeat'], secs => 200);
            my $m48Check = MockTrack->new(id => 9944, url => 'file:///music/v14/m48_chk.flac', title => 'M48 Chk', artist => 'M48C', album => 'M48C1', genre => 'Afrobeat', secs => 200);
            my $m48Client = MockClient->new('cc:dd:ee:00:00:a2');
            local @main::CLIENTS = ($m48Client);
            local $main::TRACKS_BY_URL{$m48Old->url}  = $m48Old;
            local $main::TRACKS_BY_URL{$m48Cand->url} = $m48Cand;
            local $main::MOCK_PERSISTENT{$m48Old->url}  = { rating => 80 };
            local $main::MOCK_PERSISTENT{$m48Cand->url} = { rating => 85 };
            local *Slim::Player::Playlist::playList = sub { [$m48Old] };
            local *Slim::Player::Playlist::shuffle  = sub { 0 };
            my $runner = Plugins::OmniFlow::Plugin::_buildCandidateEntry($m48Cand, { acoustic => 70, taste => 0, tasteBasis => 'off', pop => 0, total => 70, route => 'rated' }, 85);
            delete $runner->{genres};
            $runner->{genre} = '';
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl({
                client         => $m48Client,
                profile        => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'm48_p', name => 'M48', genreCooldown => 3, trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, dedupeSongVersions => 0, tasteSource => 'off', popularityMode => 'off' },
                attempt        => 1,
                wanted         => 1,
                selected       => [$m48Old],
                roundRunnerUps => [$runner],
                skipStats      => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
                cb             => sub {},
            });
            my $m48Feed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($m48Client->id);
            my $m48Seq = ($m48Feed->{rounds}[0] && defined $m48Feed->{rounds}[0]{seq}) ? $m48Feed->{rounds}[0]{seq} : -1;
            my $m48Res = Plugins::OmniFlow::Plugin::replaceLiveDstmTrack({ player => $m48Client->id, seq => $m48Seq, replaceIndex => 0, candidateUrl => $m48Cand->url });
            ok($m48Res && $m48Res->{status} eq 'ok', 'v1.4.0 M48 replaceLiveDstmTrack succeeds when runner omits genre fields');
            local *Slim::Player::Playlist::playList = sub { [] };
            my $m48Snap = Plugins::OmniFlow::Plugin::_buildCooldownSnapshot($m48Client, [], []);
            is(Plugins::OmniFlow::Plugin::_violatesCooldown($m48Client, $m48Check, [], { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, genreCooldown => 3, trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, dedupeSongVersions => 0 }, $m48Snap), 3, 'v1.4.0 M48 replaceLiveDstmTrack resolves secondary genre Afrobeat via objectForUrl fallback');
        }

        # Live dontStopTheMusic wanted clamping: genreJourneySteps=3 with tracksToAdd=2 & seedJumpInterval=5 with tracksToAdd=2
        {
            my $stepProf = { journeyMode => 'genre_journey', genreJourney => 'Rock, Pop', genreJourneySteps => 3 };
            is(Plugins::OmniFlow::Plugin::_getExplorationStepWanted($stepProf, 0, 2), 2, 'v1.4.0 _getExplorationStepWanted keeps full batch 2 at offset 0 of step 3');
            is(Plugins::OmniFlow::Plugin::_getExplorationStepWanted($stepProf, 2, 2), 1, 'v1.4.0 _getExplorationStepWanted clamps batch to 1 at offset 2 of step 3');

            my $sjStepProf = { journeyMode => 'seed_jump', seedJumpInterval => 5 };
            is(Plugins::OmniFlow::Plugin::_getExplorationStepWanted($sjStepProf, 2, 2), 2, 'v1.4.0 _getExplorationStepWanted keeps 2 before seed jump 5');
            is(Plugins::OmniFlow::Plugin::_getExplorationStepWanted($sjStepProf, 4, 2), 1, 'v1.4.0 _getExplorationStepWanted clamps batch to 1 before seed jump 5');

            my $clClient = MockClient->new('cc:dd:ee:00:00:a3');
            my $clTrack1 = MockTrack->new(id => 9945, url => 'file:///music/v14/cl_1.flac', title => 'CL 1', artist => 'CL1A', album => 'CLAlb1', genre => 'Rock', secs => 200);
            my $clTrack2 = MockTrack->new(id => 9946, url => 'file:///music/v14/cl_2.flac', title => 'CL 2', artist => 'CL2A', album => 'CLAlb2', genre => 'Jazz', secs => 200);
            local $main::TRACKS_BY_URL{$clTrack1->url} = $clTrack1;
            local $main::TRACKS_BY_URL{$clTrack2->url} = $clTrack2;
            local $main::MOCK_PERSISTENT{$clTrack1->url} = { rating => 85 };
            local $main::MOCK_PERSISTENT{$clTrack2->url} = { rating => 85 };
            local *Slim::Player::Playlist::playList = sub { [$clTrack1] };
            local $main::CURRENT_TRACK = $clTrack1;
            local $main::CURRENT_SONG  = $clTrack1;
            # Advance count to 4 (2 rounds of 2 tracks added)
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl({
                client => $clClient,
                profile => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'cl_init', name => 'CLI', genreCooldown => 0, tasteSource => 'off', popularityMode => 'off' },
                attempt => 1,
                wanted => 4,
                selected => [$clTrack1, $clTrack1, $clTrack1, $clTrack1],
                skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
                cb => sub {},
            });
            local $main::CLIENT_PREFS{$clClient->id}{activeProfileId} = 'cl_prof';
            my $prefs = Slim::Utils::Prefs::preferences('plugin.omniflow');
            my $origJson = $prefs->get('profilesJson');
            $prefs->set('profilesJson', Plugins::OmniFlow::Plugin::to_json([{
                %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()},
                id => 'cl_prof', name => 'CL', journeyMode => 'seed_jump', seedJumpInterval => 5, tracksToAdd => 2, trackRepeatDays => 0, artistCooldown => 0, albumCooldown => 0, trackCooldown => 0, genreCooldown => 0, mixSource => 'musicip',
            }]));
            $fakeSth->{rows} = [ [$clTrack2->url] ];
            $fakeSth->{idx}  = 0;
            my ($wAt4, $nAt4, $wAt5, $nAt5) = (0, '', 0, '');
            {
                no warnings 'redefine';
                local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub {
                    my ($st) = @_;
                    $wAt4 = $st->{wanted};
                    $nAt4 = $st->{explorationNote} || '';
                    $st->{cb}->($clClient, [$clTrack1->url]);
                };
                Plugins::OmniFlow::Plugin::dontStopTheMusic($clClient, sub {});
            }
            # Finalize 1 track so clientAddedCount hits exactly 5
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl({
                client => $clClient,
                profile => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'cl_prof', name => 'CL', journeyMode => 'seed_jump', seedJumpInterval => 5, tracksToAdd => 2, genreCooldown => 0, tasteSource => 'off', popularityMode => 'off' },
                attempt => 1,
                wanted => 1,
                selected => [$clTrack1],
                skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
                cb => sub {},
            });
            $fakeSth->{rows} = [ [$clTrack2->url] ];
            $fakeSth->{idx}  = 0;
            {
                no warnings 'redefine';
                local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub {
                    my ($st) = @_;
                    $wAt5 = $st->{wanted};
                    $nAt5 = $st->{explorationNote} || '';
                    $st->{cb}->($clClient, [$clTrack2->url]);
                };
                Plugins::OmniFlow::Plugin::dontStopTheMusic($clClient, sub {});
            }
            is($wAt4, 1, 'v1.4.0 dontStopTheMusic clamps tracksToAdd=2 to 1 at count=4 before seedJumpInterval=5');
            is($nAt4, '', 'v1.4.0 dontStopTheMusic does not fire seed jump prematurely at count=4');
            is($wAt5, 2, 'v1.4.0 dontStopTheMusic uses full tracksToAdd=2 at count=5');
            ok($nAt5 =~ /^Seed jump: Jazz/, 'v1.4.0 dontStopTheMusic fires seed jump at exact count=5 even when tracksToAdd=2');
            $prefs->set('profilesJson', $origJson);
        }

        # Seed hard filters: unratedMode=exclude with minRating=0, popularityMode=only, trackRepeatDays+dedupeSongVersions, dryRun=1 year check, multi-batch fallback
        {
            my $sfUnr = MockTrack->new(id => 9950, url => 'file:///music/v14/sf_unr.flac', title => 'SF Unr', artist => 'SFU', album => 'SF1', genre => 'Pop', secs => 200, year => 2000);
            my $sfObs = MockTrack->new(id => 9951, url => 'file:///music/v14/sf_obs.flac', title => 'SF Obs', artist => 'SFO', album => 'SF2', genre => 'Pop', secs => 200, year => 2000);
            my $sfRec = MockTrack->new(id => 9952, url => 'file:///music/v14/sf_rec.flac', title => 'Hit Song', artist => 'SFR', album => 'SF3', genre => 'Pop', secs => 200, year => 2000);
            my $sfVer = MockTrack->new(id => 9953, url => 'file:///music/v14/sf_ver.flac', title => 'Hit Song (Live)', artist => 'SFR', album => 'SF4', genre => 'Pop', secs => 200, year => 2000);
            my $sfOk  = MockTrack->new(id => 9954, url => 'file:///music/v14/sf_ok.flac',  title => 'Popular Gem', artist => 'SFG', album => 'SF5', genre => 'Pop', secs => 200, year => 2000);
            local $main::TRACKS_BY_URL{$sfUnr->url} = $sfUnr;
            local $main::TRACKS_BY_URL{$sfObs->url} = $sfObs;
            local $main::TRACKS_BY_URL{$sfRec->url} = $sfRec;
            local $main::TRACKS_BY_URL{$sfVer->url} = $sfVer;
            local $main::TRACKS_BY_URL{$sfOk->url}  = $sfOk;
            my $nowTs = time();
            local $main::MOCK_PERSISTENT{$sfUnr->url} = {};
            local $main::MOCK_PERSISTENT{$sfObs->url} = { rating => 80 };
            local $main::MOCK_PERSISTENT{$sfRec->url} = { rating => 80, lastPlayed => ($nowTs - 3600) };
            local $main::MOCK_PERSISTENT{$sfVer->url} = { rating => 80 };
            local $main::MOCK_PERSISTENT{$sfOk->url}  = { rating => 80 };

            my $lbRecKey = Plugins::OmniFlow::Plugin::_buildSongVersionKey('SFO', 'SF Obs');
            my $lbOkKey  = Plugins::OmniFlow::Plugin::_buildSongVersionKey('SFG', 'Popular Gem');
            Plugins::OmniFlow::Plugin::_cacheSet('lb_global_recordings_1000', {
                $lbRecKey => 10,
                $lbOkKey  => 92,
                Plugins::OmniFlow::Plugin::_buildSongVersionKey('SFR', 'Hit Song') => 90,
            });
            Plugins::OmniFlow::Plugin::_cacheSet('lb_global_artists_1000', {});

            # Batch 1 returns sfUnr/sfObs/sfRec/sfVer (all blocked), batch 2 returns sfOk
            my $batchCall = 0;
            my $batchRows = [
                [ [$sfUnr->url], [$sfObs->url], [$sfRec->url], [$sfVer->url] ],
                [ [$sfOk->url] ],
            ];
            my $bSth = bless { rows => [], idx => 0 }, 'LocalBatchSth';
            {
                no warnings 'once';
                *LocalBatchSth::execute = sub {
                    my $s = shift;
                    my $idx = $batchCall++;
                    $s->{rows} = ($idx < @$batchRows) ? $batchRows->[$idx] : [];
                    $s->{idx}  = 0;
                    1;
                };
                *LocalBatchSth::fetchrow_array = sub {
                    my $s = shift;
                    return () if $s->{idx} >= @{$s->{rows}};
                    return @{$s->{rows}[$s->{idx}++]};
                };
                *LocalBatchSth::finish = sub { 1 };
            }
            my $bDbh = bless { sth => $bSth }, 'LocalBatchDbh';
            {
                no warnings 'once';
                *LocalBatchDbh::prepare_cached = sub { shift->{sth} };
                *LocalBatchDbh::selectall_arrayref = sub {
                    my ($self, $sql, $attr, @args) = @_;
                    if ($sql =~ /JOIN\s+tracks/i) {
                        return [ [ 'Hit Song', 'SFR', ($nowTs - 3600) ] ];
                    }
                    return [ map {
                        my $m = $main::MOCK_PERSISTENT{$_} || {};
                        [ $_, $m->{rating}, $m->{lastPlayed} || 0 ];
                    } @args ];
                };
            }
            local *Slim::Schema::dbh = sub { $bDbh };
            my $sfProf = {
                %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()},
                minRating => 0,
                unratedMode => 'exclude',
                popularityMode => 'only',
                popularityStrictness => 'normal',
                popularitySource => 'listenbrainz',
                trackRepeatDays => 7,
                dedupeSongVersions => 1,
                minYear => 1990,
                maxYear => 2010,
                yearSource => 'musicbrainz_first',
            };
            my $dryFlagSeen = -1;
            my $mbQueuedCount = 0;
            {
                no warnings 'redefine';
                my $origYear = \&Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear;
                local *Plugins::OmniFlow::Plugin::_resolveEffectiveTrackYear = sub {
                    my ($t, $p, $dr) = @_;
                    $dryFlagSeen = $dr ? 1 : 0;
                    return $origYear->($t, $p, $dr);
                };
                local *Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch = sub { $mbQueuedCount++; };
                my $picked = Plugins::OmniFlow::Plugin::_findExplorationSeedTrack($sfProf, '', 'Pop', '', {}, { dryRun => 1 });
                is(($picked ? $picked->url : ''), $sfOk->url, 'v1.4.0 seed filter skips unrated (with minRating=0), low-popularity, recent repeat, & song-version duplicate across batches');
                is($dryFlagSeen, 1, 'v1.4.0 _findExplorationSeedTracks forwards dryRun=1 to _resolveEffectiveTrackYear');
                is($mbQueuedCount, 0, 'v1.4.0 dry-run seed selection does not queue MusicBrainz HTTP lookups');
            }
        }

        # N-25, N-26 & genreJourney caps
        {
            my $bigRoute = join(', ', map { "G$_" } (1 .. 30));
            my $capped = Plugins::OmniFlow::Plugin::_parseGenreJourney($bigRoute);
            is(scalar(@$capped), 20, 'v1.4.0 _parseGenreJourney caps parsed steps at 20');
            my $longSan = Plugins::OmniFlow::Plugin::_sanitizeProfile({ id => 'cap', genreJourney => ('Rock,' x 130) }, 'cap');
            ok(length($longSan->{genreJourney}) <= 500, 'v1.4.0 _sanitizeProfile caps genreJourney string length at 500 chars');

            no warnings 'redefine';
            local *Slim::Utils::Strings::cstring = sub {
                my ($c, $k) = @_;
                return 'Parcours'    if $k eq 'PLUGIN_OMNIFLOW_EXPL_JOURNEY';
                return 'Seed-sprong' if $k eq 'PLUGIN_OMNIFLOW_EXPL_SEED_JUMP';
                return undef;
            };
            is(Plugins::OmniFlow::Plugin::_explText(undef, 'JOURNEY', 'Journey'), 'Parcours', 'v1.4.0 N-26 _explText reads localized cstring when available');
            is(Plugins::OmniFlow::Plugin::_explText(undef, 'SEED_JUMP', 'Seed jump'), 'Seed-sprong', 'v1.4.0 N-30 _explText returns localized Seed-sprong distinct from English default');
            {
                local *Slim::Utils::Strings::cstring = sub { return undef; };
                is(Plugins::OmniFlow::Plugin::_explText(undef, 'SEED_JUMP', 'Seed jump'), 'Seed jump', 'v1.4.0 N-30 _explText falls back to Seed jump when cstring returns undef');
            }

            # N-25: dry-run clears stale lastExplorationNote when round does not jump
            my $n25Job = {
                id => 'n25_job',
                status => 'running',
                startedAt => [ Time::HiRes::gettimeofday() ],
                timeLimitSec => 60,
                maxRounds => 5,
                rounds => 1,
                targetCount => 10,
                tracks => [ { title => 'T1', artist => 'A1', genre => 'Rock' } ],
                dryRunHistory => [],
                libraryId => '',
                libraryViewSize => 0,
                seedOrigin => 'custom',
                seedsUsed => [$defDisco],
                usedSeedUrls => { $defDisco->url => 1 },
                seedQueue => [$defPop],
                backupSeeds => [],
                addedUrlMap => {},
                lastExplorationNote => 'Seed jump: Jazz',
                lastJourneyTarget => 'OldTarget',
                client => $m28Client,
                profile => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'n25', name => 'N25', journeyMode => 'seed_jump', seedJumpInterval => 5, mixSource => 'musicip', tasteSource => 'off', popularityMode => 'off' },
                skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
            };
            local *Plugins::OmniFlow::Plugin::_fetchNextDryRunBatch = sub { };
            Plugins::OmniFlow::Plugin::_startNextDryRunRound($n25Job);
            is($n25Job->{lastExplorationNote}, '', 'v1.4.0 N-25 _startNextDryRunRound resets stale lastExplorationNote on non-jump round');
            is($n25Job->{lastJourneyTarget}, '', 'v1.4.0 N-25 _startNextDryRunRound resets stale lastJourneyTarget on non-journey round');

            # Adjustable dry-run timeLimitSec (60/90/120 accepted; clamped at 120)
            local *Plugins::OmniFlow::Plugin::_getFrequentSeedTracks = sub { [$defDisco] };
            my $t60Id = Plugins::OmniFlow::Plugin::startProfileTestRun({
                profile => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 't60', name => 'T60' },
                timeLimitSec => 60,
                deterministicSeed => 1,
            });
            is(Plugins::OmniFlow::Plugin::getProfileTestStatus($t60Id)->{timeLimitSec}, 60, 'v1.4.0 startProfileTestRun accepts 60s timeLimitSec');
            my $t200Id = Plugins::OmniFlow::Plugin::startProfileTestRun({
                profile => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 't200', name => 'T200' },
                timeLimitSec => 200,
                deterministicSeed => 1,
            });
            is(Plugins::OmniFlow::Plugin::getProfileTestStatus($t200Id)->{timeLimitSec}, 120, 'v1.4.0 startProfileTestRun caps timeLimitSec at 120s');
        }

        # Seed performance & hard cooldown filter + Review 1 #1 / N-28 / N-29 + Review 1 #3 seedOverride & profile switch phase
        {
            no warnings 'redefine';
            my $perfClient = MockClient->new('dd:ee:ff:00:00:b1');
            my $pSeed1 = MockTrack->new(id => 9960, url => 'file:///music/v14/p_seed1.flac', title => 'PSeed 1', artist => 'HotArtist', album => 'PAlb1', genre => 'Disco', secs => 200);
            my $pSeed2 = MockTrack->new(id => 9961, url => 'file:///music/v14/p_seed2.flac', title => 'PSeed 2', artist => 'CoolArtist', album => 'PAlb2', genre => 'Disco', secs => 200);
            local $main::TRACKS_BY_URL{$pSeed1->url} = $pSeed1;
            local $main::TRACKS_BY_URL{$pSeed2->url} = $pSeed2;
            local $main::MOCK_PERSISTENT{$pSeed1->url} = { rating => 90 };
            local $main::MOCK_PERSISTENT{$pSeed2->url} = { rating => 90 };
            local *Slim::Player::Playlist::playList = sub { [$pSeed1] };
            local $main::CURRENT_TRACK = $pSeed1;
            local $main::CURRENT_SONG  = $pSeed1;

            my ($genreQueries, $trackQueries, $recentQueries) = (0, 0, 0);
            my $perfDbh = bless {}, 'PerfDbh';
            {
                no warnings 'once';
                *PerfDbh::selectall_arrayref = sub {
                    my ($self, $sql, $attr, @args) = @_;
                    if ($sql =~ /FROM genres\s*$/i) {
                        $genreQueries++;
                        return [ [1, 'Rock'], [2, 'Disco'] ];
                    }
                    if ($sql =~ /JOIN\s+tracks/i && $sql =~ /lastPlayed/i) {
                        $recentQueries++;
                        return [];
                    }
                    if ($sql =~ /FROM tracks t\s+JOIN genre_track/i) {
                        $trackQueries++;
                        return [ [$pSeed1->url], [$pSeed2->url] ];
                    }
                    if ($sql =~ /FROM tracks t\s+WHERE/i) {
                        $trackQueries++;
                        return [ [$pSeed1->url], [$pSeed2->url] ];
                    }
                    return [ map {
                        my $m = $main::MOCK_PERSISTENT{$_} || {};
                        [ $_, $m->{rating}, $m->{lastPlayed} || 0 ];
                    } @args ];
                };
            }
            local *Slim::Schema::dbh = sub { $perfDbh };

            # Review 1 #1: unknown genre with populated genres table immediately returns [] with 0 track queries
            my $missSeeds = Plugins::OmniFlow::Plugin::_findExplorationSeedTracks(
                { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, minRating => 60, trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, genreCooldown => 0 },
                '', 'NonExistentTypoGenre', '', {}, 1
            );
            is(scalar(@$missSeeds), 0, 'v1.4.0 Review1-1 unknown genre returns [] when genres table has entries');
            is($trackQueries, 0, 'v1.4.0 Review1-1 unknown genre triggers 0 full-library track queries');

            # Review 1 #4: cooldown filter via $opts->{client} skips artist on cooldown ($pSeed1) and selects $pSeed2
            my $cdSeed = Plugins::OmniFlow::Plugin::_findExplorationSeedTrack(
                { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, minRating => 60, trackCooldown => 10, artistCooldown => 6, albumCooldown => 0, genreCooldown => 0, trackRepeatDays => 7, dedupeSongVersions => 1 },
                '', 'Disco', '', {}, { client => $perfClient }
            );
            is(($cdSeed ? $cdSeed->url : ''), $pSeed2->url, 'v1.4.0 Review1-4 seed cooldown filter skips HotArtist in playlist and picks CoolArtist');

            # N-28: shared recentSongKeysCache across hops queries lastPlayed history only once
            $recentQueries = 0;
            my $hopOpts = { client => $perfClient, recentSongKeysCache => {} };
            my $hopProf = { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, minRating => 60, trackRepeatDays => 7, dedupeSongVersions => 1, trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, genreCooldown => 0 };
            Plugins::OmniFlow::Plugin::_findExplorationSeedTracks($hopProf, '', 'Disco', '', {}, 1, $hopOpts);
            Plugins::OmniFlow::Plugin::_findExplorationSeedTracks($hopProf, '', 'Rock',  '', {}, 1, $hopOpts);
            is($recentQueries, 1, 'v1.4.0 N-28 recentSongKeysCache reuses lastPlayed query across journey hops');

            # Review 1 #3: invalid seedOverride still keeps genre_journey active; setPlayerProfile resets journey phase to step 0
            my $ovClient = MockClient->new('dd:ee:ff:00:00:b2');
            local $main::CLIENT_PREFS{$ovClient->id}{activeProfileId} = 'ov_j';
            my $prefs = Slim::Utils::Prefs::preferences('plugin.omniflow');
            my $origJson = $prefs->get('profilesJson');
            $prefs->set('profilesJson', Plugins::OmniFlow::Plugin::to_json([{
                %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()},
                id => 'ov_j', name => 'OVJ', journeyMode => 'genre_journey', genreJourney => 'Rock, Disco', genreJourneySteps => 2, trackRepeatDays => 0, artistCooldown => 0, albumCooldown => 0, trackCooldown => 0, genreCooldown => 0, mixSource => 'musicip',
            }]));
            # Simulate 2 previously added tracks then switch profile to reset exploration phase to step 0
            Plugins::OmniFlow::Plugin::_finalizeSelectionImpl({
                client => $ovClient, profile => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, id => 'default', name => 'D', genreCooldown => 0, tasteSource => 'off', popularityMode => 'off' },
                attempt => 1, wanted => 2, selected => [$pSeed1, $pSeed2],
                skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
                cb => sub {},
            });
            Plugins::OmniFlow::Plugin::setPlayerProfile({ client => $ovClient, profileId => 'ov_j' });
            my $ovNote = '';
            {
                local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub {
                    my ($st) = @_;
                    $ovNote = $st->{explorationNote} || '';
                    $st->{cb}->($ovClient, [$pSeed2->url]) if $st->{cb};
                };
                Plugins::OmniFlow::Plugin::dontStopTheMusic($ovClient, sub {}, 'ov_j', 'file:///music/v14/does_not_exist.flac');
            }
            like_check: {
                ok($ovNote =~ /Rock/i, "v1.4.0 Review1-3 profile switch resets journey to step 1 (Rock) & invalid seedOverride does not disable journey (got='$ovNote')");
            }
            $prefs->set('profilesJson', $origJson);

            # Review 8894b70 #2 + Claude Review Blockers #1/#2: SQL pre-filtering, non-empty libraryId bind order & global ratingSource
            my ($seenSeedSql, @seenSeedArgs) = ('');
            my $pSeedRl = MockTrack->new(id => 9962, url => 'file:///music/v14/p_seed_rl.flac', title => 'RL Seed', artist => 'RLArtist', album => 'RLAlb', genre => 'Disco', secs => 210);
            local $main::TRACKS_BY_URL{$pSeedRl->url} = $pSeedRl;
            local $main::MOCK_PERSISTENT{$pSeedRl->url} = { rating => undef };
            local $main::MOCK_LIBRARY_TRACKS{'lib_hi_res'} = { $pSeed2->id => 1, $pSeedRl->id => 1 };
            {
                no warnings 'once';
                *PrefSqlDbh::selectall_arrayref = sub {
                    my ($self, $sql, $attr, @args) = @_;
                    return [ [1, 'Rock'], [2, 'Disco'] ] if $sql =~ /FROM genres\s*$/i;
                    if ($sql =~ /FROM tracks t\s+JOIN genre_track/i) {
                        $seenSeedSql  = $sql;
                        @seenSeedArgs = @args;
                        my $idx = 0;
                        my $genreArg = $args[$idx++];
                        my $libArg   = ($sql =~ /lt\.library = \?/) ? $args[$idx++] : '';
                        my $minDArg  = ($sql =~ /t\.secs >= \?/) ? $args[$idx++] : 0;
                        my $maxDArg  = ($sql =~ /t\.secs <= \?/) ? $args[$idx++] : 0;
                        my $ratArg   = ($sql =~ /tp\.rating >= \?/) ? $args[$idx++] : 0;
                        # Simulate real SQLite placeholder binding so swapped genreId/libraryId returns 0 rows
                        return [] unless defined $genreArg && "$genreArg" eq '2';
                        if ($sql =~ /lt\.library = \?/) {
                            return [] unless defined $libArg && "$libArg" eq 'lib_hi_res';
                        }
                        if ($sql =~ /LEFT JOIN tracks_persistent tp/i) {
                            return [ [$pSeed2->url] ] if !$ratArg || $ratArg <= 90;
                            return [];
                        }
                        return [ [$pSeedRl->url] ];
                    }
                    return [ map {
                        my $m = $main::MOCK_PERSISTENT{$_} || {};
                        [ $_, $m->{rating}, $m->{lastPlayed} || 0 ];
                    } @args ];
                };
            }
            my $prefSqlDbh = bless {}, 'PrefSqlDbh';
            local *Slim::Schema::dbh = sub { $prefSqlDbh };
            {
                local $main::PREFS{ratingSource} = 'lms_persistent';
                my $libSeed = Plugins::OmniFlow::Plugin::_findExplorationSeedTrack(
                    { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, libraryViewMode => 'fixed', libraryViewId => 'lib_hi_res', minRating => 80, unratedMode => 'exclude', minDurationSec => 90, maxDurationSec => 400, trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, genreCooldown => 0, trackRepeatDays => 0 },
                    'lib_hi_res', 'Disco', '', {}
                );
                ok($seenSeedSql =~ /JOIN library_track lt ON lt\.track = t\.id/ && $seenSeedSql =~ /lt\.library = \?/, 'v1.4.0 seed query joins library_track when libraryId is non-empty');
                is(($seenSeedArgs[0] // ''), '2', 'v1.4.0 seed SQL binds genreId before libraryId');
                is(($seenSeedArgs[1] // ''), 'lib_hi_res', 'v1.4.0 seed SQL binds non-empty libraryId in lt.library = ? position');
                is(($libSeed ? $libSeed->url : ''), $pSeed2->url, 'v1.4.0 seed selection succeeds with non-empty libraryId when placeholder order matches');
                ok($seenSeedSql =~ /LEFT JOIN tracks_persistent tp ON tp\.url = t\.url/ && $seenSeedSql =~ /tp\.rating >= \?/, 'v1.4.0 SQL pre-filter joins tracks_persistent when global ratingSource=lms_persistent');
                ok($seenSeedSql =~ /t\.secs >= \?/ && $seenSeedSql =~ /t\.secs <= \?/ && grep({ $_ eq '80' } @seenSeedArgs) && grep({ $_ eq '90' } @seenSeedArgs), 'v1.4.0 SQL pre-filter pushes min/max duration and minRating binds into seed query');
            }

            # Claude Blocker #2: global ratingSource=ratings_light / trackstat omits tracks_persistent SQL filter so external-rated seeds are not dropped
            {
                local $INC{'Plugins/RatingsLight/Plugin.pm'} = 1;
                local $INC{'Plugins/TrackStat/Plugin.pm'} = 1;
                local $Slim::Utils::PluginManager::ENABLED{'Plugins::RatingsLight::Plugin'} = 1;
                local $Slim::Utils::PluginManager::ENABLED{'Plugins::TrackStat::Plugin'} = 1;
                no warnings 'redefine', 'once';
                local *Plugins::RatingsLight::Plugin::getRating = sub { my ($tr) = @_; return ($tr && $tr->url eq $pSeedRl->url) ? 90 : undef; };
                local *Plugins::TrackStat::Plugin::getRating    = sub { my ($tr) = @_; return ($tr && $tr->url eq $pSeedRl->url) ? 85 : undef; };

                for my $src ('ratings_light', 'trackstat') {
                    $seenSeedSql = '';
                    local $main::PREFS{ratingSource} = $src;
                    my $extSeed = Plugins::OmniFlow::Plugin::_findExplorationSeedTrack(
                        { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, libraryViewMode => 'fixed', libraryViewId => 'lib_hi_res', minRating => 80, unratedMode => 'exclude', minDurationSec => 90, maxDurationSec => 400, trackCooldown => 0, artistCooldown => 0, albumCooldown => 0, genreCooldown => 0, trackRepeatDays => 0 },
                        'lib_hi_res', 'Disco', '', {}
                    );
                    ok($seenSeedSql !~ /tracks_persistent/i, "v1.4.0 seed SQL omits tracks_persistent join when global ratingSource=$src");
                    is(($extSeed ? $extSeed->url : ''), $pSeedRl->url, "v1.4.0 seed selection picks external-rated track under libraryId + ratingSource=$src");
                }
            }

            # MusicIP closure leak regression check: self-passing $sendRequest frees $state immediately after HTTP lifecycle (including Latin-1 retry)
            if (eval { require Scalar::Util; defined(&Scalar::Util::weaken); }) {
                my $mipWeak;
                {
                    my $mipSeed = MockTrack->new(id => 9963, url => "file:///music/Caf\x{e9}/01.flac", title => 'Cafe', artist => 'Art', album => 'Alb', genre => 'Disco', secs => 200);
                    my $mipState = {
                        client          => $perfClient,
                        profile         => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, mixSource => 'musicip', maxRetries => 1 },
                        seeds           => [$mipSeed],
                        selected        => [],
                        fallbackUnrated => [],
                        seenUrls        => {},
                        triedSeeds      => {},
                        latin1Retried   => {},
                        attempt         => 0,
                        maxRetries      => 1,
                        wanted          => 1,
                        skipStats       => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
                        cb              => sub {},
                    };
                    $mipWeak = $mipState;
                    Scalar::Util::weaken($mipWeak);
                    local $main::NEXT_HTTP_ERROR = '500 Internal Server Error';
                    local $main::NEXT_HTTP_BODY  = '';
                    Plugins::OmniFlow::Plugin::_fetchMusicIpMix($mipState);
                    is($mipState->{latin1Retried}{$mipSeed->url}, 1, 'v1.4.0 _fetchMusicIpMix retries accented paths with ISO-8859-1 on HTTP 500');
                }
                ok(!defined($mipWeak), 'v1.4.0 _fetchMusicIpMix releases state without closure reference cycle leak');
            }
        }
    }
}

# Candidate lookups must batch via rs('Track'), deduplicate/filter empty URLs,
# and pass checkMTime => 0 when falling back to objectForUrl.
{
    package MockBatchRS;
    sub search {
        my (undef, $q) = @_;
        $main::BATCH_QUERIES++;
        my $urls = $q->{url}{-in} || [];
        return bless { urls => $urls }, 'MockBatchRS';
    }
    sub all    { return map { $main::TRACKS_BY_URL{$_} || () } @{ $_[0]{urls} }; }
    sub single {
        my (undef, $q) = @_;
        $main::SINGLE_QUERIES++;
        return $main::TRACKS_BY_URL{ $q->{url} };
    }

    package main;
    no warnings 'redefine';
    local *Slim::Schema::rs = sub { return bless {}, 'MockBatchRS' };
    my $fileChecks = 0;
    my @fallbackArgs;
    local *Slim::Schema::objectForUrl = sub {
        my (undef, $args) = @_;
        $fileChecks++;
        push @fallbackArgs, $args;
        return undef;
    };
    local $main::BATCH_QUERIES  = 0;
    local $main::SINGLE_QUERIES = 0;

    my @tracks = map { MockTrack->new(id => 9100 + $_, url => "file:///music/batch$_.flac", title => "Batch$_", artist => "A$_", album => 'X', genre => 'Pop', secs => 200) } 1 .. 300;
    $main::TRACKS_BY_URL{ $_->url } = $_ for @tracks;

    my $inputUrls = [ undef, '', (map { $_->url } @tracks), $tracks[0]->url, $tracks[1]->url ];
    my $found = Plugins::OmniFlow::Plugin::_batchFetchTracksByUrl($inputUrls);
    is(scalar(keys %$found), 300, 'batch lookup returns every unique valid track');
    is($main::BATCH_QUERIES, 2, 'batch lookup deduplicates and uses one query per 250 URLs');

    ok(Plugins::OmniFlow::Plugin::_findTrackByUrl($tracks[0]->url), 'single lookup finds known track');
    is($fileChecks, 0, 'no objectForUrl file check for known tracks');

    ok(!defined(Plugins::OmniFlow::Plugin::_findTrackByUrl(undef)), 'single lookup returns undef for undef URL');
    ok(!defined(Plugins::OmniFlow::Plugin::_findTrackByUrl('')), 'single lookup returns undef for empty URL');
    is($main::SINGLE_QUERIES, 1, 'empty/undef URLs do not query Track RS');
    is($fileChecks, 0, 'empty/undef URLs do not call objectForUrl');

    Plugins::OmniFlow::Plugin::_findTrackByUrl('file:///music/onbekend.flac');
    is($fileChecks, 1, 'unknown URL still falls back to objectForUrl');
    is((ref($fallbackArgs[0]) eq 'HASH' && defined $fallbackArgs[0]{checkMTime} ? $fallbackArgs[0]{checkMTime} : 'missing'), 0, 'fallback objectForUrl passes checkMTime => 0');

    my $evState = {
        client          => MockClient->new('aa:bb:cc:dd:ee:99'),
        profile         => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, popularityMode => 'off', tasteSource => 'off' },
        libraryId       => '',
        selected        => [],
        wanted          => 2,
        unratedSlots    => 0,
        seeds           => [$tracks[0]],
        skipStats       => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
        fallbackUnrated => [],
        seenUrls        => {},
        elapsedMs       => 0,
    };
    {
        no warnings 'redefine';
        local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub {};
        @fallbackArgs = ();
        Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($evState, $tracks[0], [{ lmsPath => '/music/missing_ev.flac', url => 'file:///music/missing_ev.flac' }], 'MusicIP');
    }
    is((ref($fallbackArgs[0]) eq 'HASH' && defined $fallbackArgs[0]{checkMTime} ? $fallbackArgs[0]{checkMTime} : 'missing'), 0, '_evaluateCandidateTracks fallback passes checkMTime => 0');

    delete $main::TRACKS_BY_URL{ $_->url } for @tracks;
}

# v1.5.0: Soft Mix Bias (rating quota, lastPlayed, playCount, added-date window in months/years)
{
    Plugins::OmniFlow::Bias::resetState();
    my $sanDef = Plugins::OmniFlow::Plugin::_sanitizeProfile({ id => 'bias_def' });
    is($sanDef->{ratingBiasPct}, 0, 'v1.5.0 default ratingBiasPct is 0');
    is($sanDef->{ratingBiasTarget}, 80, 'v1.5.0 default ratingBiasTarget is 80');
    is($sanDef->{lastPlayedBiasMode}, 'off', 'v1.5.0 default lastPlayedBiasMode is off');
    is($sanDef->{playCountBiasMode}, 'off', 'v1.5.0 default playCountBiasMode is off');
    is($sanDef->{addedBiasMode}, 'off', 'v1.5.0 default addedBiasMode is off');
    is($sanDef->{addedWindowValue}, 0, 'v1.5.0 default addedWindowValue is 0');
    is($sanDef->{addedWindowUnit}, 'years', 'v1.5.0 default addedWindowUnit is years');

    my $sanClamp = Plugins::OmniFlow::Plugin::_sanitizeProfile({
        id                     => 'bias_clamp',
        ratingBiasPct          => 150,
        ratingBiasTarget       => -5,
        lastPlayedBiasMode     => 'bogus',
        lastPlayedBiasStrength => 999,
        playCountBiasMode      => 'higher',
        playCountBiasStrength  => 60,
        addedBiasMode          => 'newer',
        addedBiasStrength      => 75,
        addedWindowValue       => 6,
        addedWindowUnit        => 'months',
    });
    is($sanClamp->{ratingBiasPct}, 100, 'v1.5.0 ratingBiasPct clamps to 100');
    is($sanClamp->{ratingBiasTarget}, 0, 'v1.5.0 ratingBiasTarget clamps to 0');
    is($sanClamp->{lastPlayedBiasMode}, 'off', 'v1.5.0 invalid lastPlayedBiasMode falls back to off');
    is($sanClamp->{lastPlayedBiasStrength}, 100, 'v1.5.0 lastPlayedBiasStrength clamps to 100');
    is($sanClamp->{playCountBiasMode}, 'higher', 'v1.5.0 valid playCountBiasMode preserved');
    is($sanClamp->{addedWindowValue}, 6, 'v1.5.0 addedWindowValue preserved');
    is($sanClamp->{addedWindowUnit}, 'months', 'v1.5.0 addedWindowUnit months preserved');

    my $now = 1750000000;
    my $offRes = Plugins::OmniFlow::Bias::_computeTrackBiasScore({ lastPlayed => 0, playCount => 0, added => $now - 86400 }, $sanDef, $now);
    is($offRes->{active}, 0, 'v1.5.0 default-off bias profile is inactive');
    is($offRes->{blendWeight}, 0, 'v1.5.0 default-off bias has zero blendWeight');

    # lastPlayed: never played (0/undef) scores 100 for least_recent, 0 for most_recent
    my $lpLeastProf = { lastPlayedBiasMode => 'least_recent', lastPlayedBiasStrength => 80 };
    my $lpMostProf  = { lastPlayedBiasMode => 'most_recent',  lastPlayedBiasStrength => 80 };
    is(Plugins::OmniFlow::Bias::_computeTrackBiasScore({ lastPlayed => undef }, $lpLeastProf, $now)->{score}, 100, 'v1.5.0 never-played scores 100 for least_recent');
    is(Plugins::OmniFlow::Bias::_computeTrackBiasScore({ lastPlayed => 0 },     $lpMostProf,  $now)->{score}, 0,   'v1.5.0 never-played scores 0 for most_recent');
    my $lpOld = Plugins::OmniFlow::Bias::_computeTrackBiasScore({ lastPlayed => $now - 300 * 86400 }, $lpLeastProf, $now)->{score};
    my $lpNew = Plugins::OmniFlow::Bias::_computeTrackBiasScore({ lastPlayed => $now - 2 * 86400 },   $lpLeastProf, $now)->{score};
    ok($lpOld > $lpNew, 'v1.5.0 least_recent prefers older play over recent play');

    # playCount: lower vs higher
    my $pcLowProf  = { playCountBiasMode => 'lower',  playCountBiasStrength => 70 };
    my $pcHighProf = { playCountBiasMode => 'higher', playCountBiasStrength => 70 };
    ok(Plugins::OmniFlow::Bias::_computeTrackBiasScore({ playCount => 1 },  $pcLowProf,  $now)->{score} >
       Plugins::OmniFlow::Bias::_computeTrackBiasScore({ playCount => 40 }, $pcLowProf,  $now)->{score}, 'v1.5.0 lower playCount favors low-count track');
    ok(Plugins::OmniFlow::Bias::_computeTrackBiasScore({ playCount => 40 }, $pcHighProf, $now)->{score} >
       Plugins::OmniFlow::Bias::_computeTrackBiasScore({ playCount => 1 },  $pcHighProf, $now)->{score}, 'v1.5.0 higher playCount favors favorite track');

    # added window in months vs years vs 0 (smooth)
    my $winMonths = Plugins::OmniFlow::Bias::_biasWindowSeconds({ addedWindowValue => 3, addedWindowUnit => 'months' });
    my $winYears  = Plugins::OmniFlow::Bias::_biasWindowSeconds({ addedWindowValue => 6, addedWindowUnit => 'years' });
    ok($winMonths > 85 * 86400 && $winMonths < 95 * 86400, 'v1.5.0 3-month window converts accurately to seconds');
    ok($winYears > 2180 * 86400 && $winYears < 2200 * 86400, 'v1.5.0 6-year window converts accurately to seconds');
    my $addNewWin = { addedBiasMode => 'newer', addedBiasStrength => 80, addedWindowValue => 6, addedWindowUnit => 'months' };
    my $inWinScore  = Plugins::OmniFlow::Bias::_computeTrackBiasScore({ added => $now - 30 * 86400 },  $addNewWin, $now)->{score};
    my $outWinScore = Plugins::OmniFlow::Bias::_computeTrackBiasScore({ added => $now - 400 * 86400 }, $addNewWin, $now)->{score};
    ok($inWinScore >= 85 && $outWinScore <= 40, 'v1.5.0 newer added-window strongly favors tracks within 6 months');
    my $addSmooth = { addedBiasMode => 'older', addedBiasStrength => 80, addedWindowValue => 0, addedWindowUnit => 'years' };
    my $oldAdd = Plugins::OmniFlow::Bias::_computeTrackBiasScore({ added => $now - 2000 * 86400 }, $addSmooth, $now)->{score};
    my $newAdd = Plugins::OmniFlow::Bias::_computeTrackBiasScore({ added => $now - 30 * 86400 },   $addSmooth, $now)->{score};
    ok($oldAdd > $newAdd, 'v1.5.0 smooth older added bias favors older library additions');

    # Rating preference quota & soft fallback
    my $rbProf = { ratingBiasPct => 60, ratingBiasTarget => 80 };
    my $rbCnt  = { ratedTotal => 0, ratedHigh => 0 };
    ok(Plugins::OmniFlow::Bias::_shouldPrioritizeRatingBias($rbCnt, $rbProf), 'v1.5.0 rating bias prioritizes high-rated initially');
    Plugins::OmniFlow::Bias::_recordRatingBiasPick($rbCnt, 90, $rbProf);
    Plugins::OmniFlow::Bias::_recordRatingBiasPick($rbCnt, 90, $rbProf);
    ok(!Plugins::OmniFlow::Bias::_shouldPrioritizeRatingBias($rbCnt, $rbProf), 'v1.5.0 rating bias relaxes once share exceeds target pct');
    Plugins::OmniFlow::Bias::_recordRatingBiasPick($rbCnt, 60, $rbProf);
    Plugins::OmniFlow::Bias::_recordRatingBiasPick($rbCnt, 60, $rbProf);
    ok(Plugins::OmniFlow::Bias::_shouldPrioritizeRatingBias($rbCnt, $rbProf), 'v1.5.0 rating bias re-engages when share drops below target pct');
    my $tLow  = MockTrack->new(url => 'file:///music/rb_low.flac',  title => 'Low',  artist => 'A', album => 'B', secs => 200);
    my $tHigh = MockTrack->new(url => 'file:///music/rb_high.flac', title => 'High', artist => 'C', album => 'D', secs => 200);
    my @rbList = ($tLow, $tHigh);
    Plugins::OmniFlow::Bias::_reorderByRatingBias(\@rbList, { 'file:///music/rb_low.flac' => 60, 'file:///music/rb_high.flac' => 90 }, 80);
    is($rbList[0]->url, 'file:///music/rb_high.flac', 'v1.5.0 rating bias promotes >= target ahead of lower eligible track');
    is(scalar(@rbList), 2, 'v1.5.0 rating bias never drops eligible tracks below target');

    # Pick-by-pick quota: 30% target over 20 tracks (10 high + 10 low, alternating) must NOT front-load all 10 high tracks
    my (@qList, %qRatings);
    for my $i (0 .. 19) {
        my $isH = ($i % 2 == 1) ? 1 : 0;
        my $u = "file:///music/q_${i}.flac";
        push @qList, MockTrack->new(url => $u, title => "Q$i", artist => "QA$i", album => "QB$i", secs => 200);
        $qRatings{$u} = $isH ? 90 : 60;
    }
    Plugins::OmniFlow::Bias::_reorderByRatingBias(\@qList, \%qRatings, 80, { ratedTotal => 0, ratedHigh => 0 }, 30);
    my $qHighFirst10 = scalar grep { ($qRatings{$_->url} || 0) >= 80 } @qList[0 .. 9];
    ok($qHighFirst10 > 0 && $qHighFirst10 < 10, "v1.5.0 pick-by-pick 30% quota does not front-load all high tracks (first10=$qHighFirst10)");

    # Per-profile counter isolation and full client reset
    Plugins::OmniFlow::Bias::resetState();
    my $cA = Plugins::OmniFlow::Bias::_getClientCounters('pl_iso', 'prof_a');
    my $cB = Plugins::OmniFlow::Bias::_getClientCounters('pl_iso', 'prof_b');
    Plugins::OmniFlow::Bias::_recordRatingBiasPick($cA, 90, $rbProf);
    is($cA->{ratedTotal}, 1, 'v1.5.0 profile A counter increments independently');
    is($cB->{ratedTotal}, 0, 'v1.5.0 profile B counter is isolated from profile A');
    Plugins::OmniFlow::Bias::resetClient('pl_iso');
    is(Plugins::OmniFlow::Bias::_getClientCounters('pl_iso', 'prof_a')->{ratedTotal}, 0, 'v1.5.0 resetClient clears all profile counters for player');

    # Drift + 100% rating bias via _evaluateCandidateTracks must keep 80+ tracks first
    {
        local %main::TRACKS_BY_URL;
        local %main::MOCK_PERSISTENT;
        my $dSeed = MockTrack->new(id => 9900, url => 'file:///music/d_seed.flac', title => 'DSeed', artist => 'DS', album => 'DSA', secs => 200, genre => 'Rock');
        $main::TRACKS_BY_URL{$dSeed->url} = $dSeed;
        my @dTracks;
        for my $i (0 .. 7) {
            my $isH = ($i < 4) ? 1 : 0;
            my $u = "file:///music/d_${i}.flac";
            my $tr = MockTrack->new(id => 9901 + $i, url => $u, title => "DT$i", artist => "DA$i", album => "DB$i", secs => 200, genre => 'Rock');
            $main::TRACKS_BY_URL{$u} = $tr;
            $main::MOCK_PERSISTENT{$u} = { rating => ($isH ? 90 : 60), lastPlayed => 0, playCount => 0, added => 0 };
            push @dTracks, $tr;
        }
        my $dClient = MockClient->new('dd:ee:ff:00:11:22');
        my $dState = {
            client        => $dClient,
            cb            => sub {},
            finalized     => 0,
            dryRun        => 1,
            profile       => {
                id               => 'd_rb',
                minRating        => 60,
                unratedMode      => 'exclude',
                mixSource        => 'musicip',
                popularityMode   => 'off',
                tasteSource      => 'off',
                journeyMode      => 'drift',
                driftStrength    => 50,
                artistCooldown   => 0,
                albumCooldown    => 0,
                trackCooldown    => 0,
                genreCooldown    => 0,
                trackRepeatDays  => 0,
                minDurationSec   => 0,
                maxDurationSec   => 600,
                ratingBiasTarget => 80,
                ratingBiasPct    => 100,
            },
            seeds         => [$dSeed],
            attempt       => 1,
            maxRetries    => 1,
            wanted        => 4,
            unratedSlots  => 0,
            selected      => [],
            seenUrls      => {},
            triedSeeds    => {},
            scoreByUrl    => {},
            ratingBiasCounters => { ratedTotal => 0, ratedHigh => 0 },
            skipStats     => {
                lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0,
                excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0,
                unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0,
            },
        };
        Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($dState, $dSeed, \@dTracks, 'MusicIP');
        my $dHighSelected = scalar grep { ($main::MOCK_PERSISTENT{$_->url}{rating} || 0) >= 80 } @{$dState->{selected}};
        is($dHighSelected, 4, 'v1.5.0 100% rating bias with Drift selects 4/4 high-rated tracks');
    }
}

# v1.6.0 Album Mode tests
{
    my $ap = Plugins::OmniFlow::Plugin::_sanitizeProfile({
        id                   => 'alb_test',
        name                 => 'Album Test',
        playbackMode         => 'albums',
        albumMinTracks       => 0,
        albumMaxTracks       => 999,
        albumMaxSeedTracks   => 50,
        albumLibraryViewMode => 'invalid_mode',
        albumRepeatMaxPct    => 150,
        albumFallbackMode    => 'invalid_fb',
    }, 'alb_test');
    is($ap->{playbackMode}, 'albums', 'v1.6.0 playbackMode albums preserved');
    is($ap->{albumMinTracks}, 1, 'v1.6.0 albumMinTracks clamped to min 1');
    is($ap->{albumMaxTracks}, 200, 'v1.6.0 albumMaxTracks clamped to max 200');
    is($ap->{albumMaxSeedTracks}, 30, 'v1.6.0 albumMaxSeedTracks clamped to max 30');
    is($ap->{albumLibraryViewMode}, 'all', 'v1.6.0 invalid albumLibraryViewMode falls back to strict all');
    is($ap->{albumRepeatMaxPct}, 100, 'v1.6.0 albumRepeatMaxPct clamped to max 100');
    is($ap->{albumFallbackMode}, 'auto_then_genre', 'v1.6.0 invalid albumFallbackMode falls back to auto_then_genre');

    my $ad = Plugins::OmniFlow::Plugin::_sanitizeProfile({ id => 'alb_def', name => 'Album Def' }, 'alb_def');
    is($ad->{playbackMode}, 'tracks', 'v1.6.0 playbackMode defaults to tracks');
    is($ad->{albumMinTracks}, 3, 'v1.6.0 albumMinTracks defaults to 3');
    is($ad->{albumMaxTracks}, 25, 'v1.6.0 albumMaxTracks defaults to 25');
    is($ad->{albumMaxSeedTracks}, 20, 'v1.6.0 albumMaxSeedTracks defaults to 20');
    is($ad->{albumRepeatMaxPct}, 0, 'v1.6.0 albumRepeatMaxPct defaults to 0 (strict)');

    # Multi-track seed detection & even cap (skipping <60s intro when enough normal tracks exist)
    my @longAlb = (
        MockTrack->new(id => 501, url => 'file:///music/Seed/01.flac', title => 'Intro', artist => 'Alpha', album => 'SeedLP', disc => 1, tracknum => 1, secs => 25),
        MockTrack->new(id => 502, url => 'file:///music/Seed/02.flac', title => 'T2', artist => 'Alpha', album => 'SeedLP', disc => 1, tracknum => 2, secs => 210),
        MockTrack->new(id => 503, url => 'file:///music/Seed/03.flac', title => 'T3', artist => 'Alpha', album => 'SeedLP', disc => 1, tracknum => 3, secs => 220),
        MockTrack->new(id => 504, url => 'file:///music/Seed/04.flac', title => 'T4', artist => 'Alpha', album => 'SeedLP', disc => 1, tracknum => 4, secs => 230),
        MockTrack->new(id => 505, url => 'file:///music/Seed/05.flac', title => 'T5', artist => 'Alpha', album => 'SeedLP', disc => 1, tracknum => 5, secs => 240),
    );
    my ($sm1, $sk1, $st1) = Plugins::OmniFlow::Albums::_detectPlayedSeeds([$longAlb[1]], 3);
    is($sm1, 'single', 'v1.6.0 single queued track detected as single mode');
    is(scalar(@$st1), 1, 'v1.6.0 single mode returns 1 seed track');

    my ($sm2, $sk2, $st2) = Plugins::OmniFlow::Albums::_detectPlayedSeeds(\@longAlb, 2);
    is($sm2, 'album', 'v1.6.0 multiple tracks from same album detected as album mode');
    is(scalar(@$st2), 2, 'v1.6.0 album seed tracks capped to maxSeeds=2');
    is($st2->[0]->title, 'T2', 'v1.6.0 _capSeedTracks skips <60s intro and picks first normal track');
    is($st2->[1]->title, 'T5', 'v1.6.0 _capSeedTracks spreads evenly to last normal track');

    # Voting & ranking (skips seed album, deduplicates URLs, sorts by votes then avg score)
    my %votes;
    my $candA1 = MockTrack->new(id => 511, url => 'file:///music/A/01.flac', title => 'A1', artist => 'Beta', album => 'AlbA', disc => 1, tracknum => 1, genre => 'Jazz');
    my $candA2 = MockTrack->new(id => 512, url => 'file:///music/A/02.flac', title => 'A2', artist => 'Beta', album => 'AlbA', disc => 1, tracknum => 2, genre => 'Jazz');
    my $candB1 = MockTrack->new(id => 513, url => 'file:///music/B/01.flac', title => 'B1', artist => 'Gamma', album => 'AlbB', disc => 1, tracknum => 1, genre => 'Rock');
    my $akA = Plugins::OmniFlow::Albums::_albumIdentity($candA1);
    my $akB = Plugins::OmniFlow::Albums::_albumIdentity($candB1);
    Plugins::OmniFlow::Albums::_recordAlbumVote(\%votes, $sk2, $longAlb[1], 100, $sk2);
    Plugins::OmniFlow::Albums::_recordAlbumVote(\%votes, $akA, $candA1, 70, $sk2);
    Plugins::OmniFlow::Albums::_recordAlbumVote(\%votes, $akA, $candA1, 90, $sk2); # duplicate URL
    Plugins::OmniFlow::Albums::_recordAlbumVote(\%votes, $akA, $candA2, 80, $sk2);
    Plugins::OmniFlow::Albums::_recordAlbumVote(\%votes, $akB, $candB1, 99, $sk2);
    my @rankedAlb = Plugins::OmniFlow::Albums::_rankVotedAlbums(\%votes);
    is(scalar(@rankedAlb), 2, 'v1.6.0 seed album excluded from votes');
    is($rankedAlb[0]{title}, 'AlbA', 'v1.6.0 album with 2 unique track votes outranks 1-vote album');
    is($rankedAlb[0]{votes}, 2, 'v1.6.0 duplicate URL vote ignored');

    # Eligibility rules: min/max tracks, avg rating ignoring unrated, repeat margin, compilation, sort order
    my $nowT = time();
    my @eligTracks = (
        MockTrack->new(id => 521, url => 'file:///music/E/2_01.flac', title => 'D2T1', artist => 'Delta', album => 'EligLP', disc => 2, tracknum => 1, secs => 200, year => 2005, genre => 'Rock'),
        MockTrack->new(id => 522, url => 'file:///music/E/1_02.flac', title => 'D1T2', artist => 'Delta', album => 'EligLP', disc => 1, tracknum => 2, secs => 200, year => 2005, genre => 'Rock'),
        MockTrack->new(id => 523, url => 'file:///music/E/1_01.flac', title => 'D1T1', artist => 'Delta', album => 'EligLP', disc => 1, tracknum => 1, secs => 200, year => 2005, genre => 'Rock'),
        MockTrack->new(id => 524, url => 'file:///music/E/1_03.flac', title => 'D1T3', artist => 'Delta', album => 'EligLP', disc => 1, tracknum => 3, secs => 200, year => 2005, genre => 'Rock'),
    );
    my $eligMeta = {
        'file:///music/E/1_01.flac' => { rating => 80, lastPlayed => $nowT - (3 * 86400) },
        'file:///music/E/1_02.flac' => { rating => 90, lastPlayed => 0 },
        'file:///music/E/1_03.flac' => { rating => 0,  lastPlayed => 0 }, # unrated must NOT pull avg down
        'file:///music/E/2_01.flac' => { rating => 0,  lastPlayed => 0 },
    };
    my $resStrictRep = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('e', \@eligTracks, $eligMeta, {
        albumMinTracks => 3, albumMaxTracks => 25, minRating => 80, trackRepeatDays => 30, albumRepeatMaxPct => 0,
    }, { now => $nowT });
    is($resStrictRep->{ok}, 0, 'v1.6.0 strict repeat margin (0%) skips album when 1 track played recently');

    my $resLooseRep = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('e', \@eligTracks, $eligMeta, {
        albumMinTracks => 3, albumMaxTracks => 25, minRating => 80, trackRepeatDays => 30, albumRepeatMaxPct => 25,
    }, { now => $nowT });
    is($resLooseRep->{ok}, 1, 'v1.6.0 repeat margin 25% allows 1/4 recently played track');
    is($resLooseRep->{avgRating}, 85, 'v1.6.0 avgRating averages rated tracks only (80+90)/2=85');
    is($resLooseRep->{tracks}[0]->title, 'D1T1', 'v1.6.0 album tracks sorted by disc then tracknum (first)');
    is($resLooseRep->{tracks}[3]->title, 'D2T1', 'v1.6.0 album tracks sorted by disc then tracknum (last)');

    my $resTooLong = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('e', \@eligTracks, $eligMeta, {
        albumMinTracks => 2, albumMaxTracks => 3, minRating => 0, trackRepeatDays => 0,
    }, { now => $nowT });
    is($resTooLong->{ok}, 0, 'v1.6.0 albumMaxTracks=3 skips 4-track album');

    my $resUnlim = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('e', \@eligTracks, $eligMeta, {
        albumMinTracks => 2, albumMaxTracks => 0, minRating => 0, trackRepeatDays => 0,
    }, { now => $nowT });
    is($resUnlim->{ok}, 1, 'v1.6.0 albumMaxTracks=0 allows unlimited album size');

    my @unratedAlb = (
        MockTrack->new(id => 531, url => 'file:///music/U/1.flac', title => 'U1', artist => 'Eps', album => 'UnrLP', disc => 1, tracknum => 1),
        MockTrack->new(id => 532, url => 'file:///music/U/2.flac', title => 'U2', artist => 'Eps', album => 'UnrLP', disc => 1, tracknum => 2),
        MockTrack->new(id => 533, url => 'file:///music/U/3.flac', title => 'U3', artist => 'Eps', album => 'UnrLP', disc => 1, tracknum => 3),
    );
    my $resUnrExcl = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('u', \@unratedAlb, {}, {
        albumMinTracks => 3, unratedMode => 'exclude',
    }, { now => $nowT });
    is($resUnrExcl->{ok}, 0, 'v1.6.0 fully unrated album excluded when unratedMode=exclude');
    my $resUnrAllow = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('u', \@unratedAlb, {}, {
        albumMinTracks => 3, unratedMode => 'allow',
    }, { now => $nowT });
    is($resUnrAllow->{ok}, 1, 'v1.6.0 fully unrated album allowed when unratedMode=allow');

    my @compAlb = (
        MockTrack->new(id => 541, url => 'file:///music/C/1.flac', title => 'C1', artist => 'VA', album => 'CompLP', compilation => 1, disc => 1, tracknum => 1),
        MockTrack->new(id => 542, url => 'file:///music/C/2.flac', title => 'C2', artist => 'VA', album => 'CompLP', compilation => 1, disc => 1, tracknum => 2),
        MockTrack->new(id => 543, url => 'file:///music/C/3.flac', title => 'C3', artist => 'VA', album => 'CompLP', compilation => 1, disc => 1, tracknum => 3),
    );
    my $resComp = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('c', \@compAlb, {}, {
        albumMinTracks => 3, excludeCompilations => 1,
    }, { now => $nowT });
    is($resComp->{ok}, 0, 'v1.6.0 compilation album skipped when excludeCompilations=1');

    local $main::USE_MOCK_DBH = 1;
    my @untaggedComp = (
        MockTrack->new(id => 544, albumId => 544, url => 'file:///music/Verzamel/1.flac', title => 'Hit1', artist => 'Artist A', album => 'Top 40', albumArtist => 'Artist A', compilation => 0, disc => 1, tracknum => 1),
        MockTrack->new(id => 545, albumId => 544, url => 'file:///music/Verzamel/2.flac', title => 'Hit2', artist => 'Artist B', album => 'Top 40', albumArtist => 'Artist A', compilation => 0, disc => 1, tracknum => 2),
        MockTrack->new(id => 546, albumId => 544, url => 'file:///music/Verzamel/3.flac', title => 'Hit3', artist => 'Artist C', album => 'Top 40', albumArtist => 'Artist A', compilation => 0, disc => 1, tracknum => 3),
        MockTrack->new(id => 547, albumId => 544, url => 'file:///music/Verzamel/4.flac', title => 'Hit4', artist => 'Artist D', album => 'Top 40', albumArtist => 'Artist A', compilation => 0, disc => 1, tracknum => 4),
    );
    my $resUntaggedComp = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('uc', \@untaggedComp, {}, {
        albumMinTracks => 3, excludeCompilations => 1,
    }, { now => $nowT });
    is($resUntaggedComp->{ok}, 0, 'v1.6.1 untagged 4-artist compilation skipped even when LMS sets $alb->contributor to Track 1 artist');
    is($resUntaggedComp->{reason}, 'compilation', 'v1.6.1 untagged 4-artist compilation reports reason=compilation');

    my @soloGuestAlb = (
        MockTrack->new(id => 548, url => 'file:///music/Solo/1.flac', title => 'S1', artist => 'SoloBand', album => 'SoloLP', compilation => 0, disc => 1, tracknum => 1, rating => 80),
        MockTrack->new(id => 549, url => 'file:///music/Solo/2.flac', title => 'S2', artist => 'SoloBand', album => 'SoloLP', compilation => 0, disc => 1, tracknum => 2, rating => 80),
        MockTrack->new(id => 550, url => 'file:///music/Solo/3.flac', title => 'S3', artist => 'SoloBand', album => 'SoloLP', compilation => 0, disc => 1, tracknum => 3, rating => 80),
        MockTrack->new(id => 551, url => 'file:///music/Solo/4.flac', title => 'S4', artist => 'GuestStar', album => 'SoloLP', compilation => 0, disc => 1, tracknum => 4, rating => 80),
    );
    my %soloMeta = map { $_->url => { rating => 80 } } @soloGuestAlb;
    my $resSoloGuest = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('sg', \@soloGuestAlb, \%soloMeta, {
        albumMinTracks => 3, excludeCompilations => 1, unratedMode => 'exclude', minRating => 60,
    }, { now => $nowT });
    is($resSoloGuest->{ok}, 1, 'v1.6.1 solo album with 1 guest track is not falsely rejected as compilation');

    my @featCollabAlb = (
        MockTrack->new(id => 552, url => 'file:///music/Feat/1.flac', title => 'F1', artist => 'DJ Host feat. Guest One', album => 'FeatLP', compilation => 0, disc => 1, tracknum => 1),
        MockTrack->new(id => 553, url => 'file:///music/Feat/2.flac', title => 'F2', artist => 'DJ Host (ft. Guest Two)', album => 'FeatLP', compilation => 0, disc => 1, tracknum => 2),
        MockTrack->new(id => 554, url => 'file:///music/Feat/3.flac', title => 'F3', artist => 'DJ Host featuring Guest Three', album => 'FeatLP', compilation => 0, disc => 1, tracknum => 3),
        MockTrack->new(id => 555, url => 'file:///music/Feat/4.flac', title => 'F4', artist => 'DJ Host [feat. Guest Four]', album => 'FeatLP', compilation => 0, disc => 1, tracknum => 4),
    );
    my %featMeta = map { $_->url => { rating => 80 } } @featCollabAlb;
    my $resFeatCollab = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('fc', \@featCollabAlb, \%featMeta, {
        albumMinTracks => 3, excludeCompilations => 1, unratedMode => 'exclude', minRating => 60,
    }, { now => $nowT });
    is($resFeatCollab->{ok}, 1, 'v1.6.1 album with Host feat./ft./featuring guest credits is not rejected as compilation');

    local $main::MOCK_ALBUM_ARTIST_ROLE5{556} = 'Metro Producer';
    my @albumArtistAlb = (
        MockTrack->new(id => 556, albumId => 556, url => 'file:///music/Prod/1.flac', title => 'P1', artist => 'Singer 1', album => 'ProdLP', albumArtist => 'Metro Producer', compilation => 0, disc => 1, tracknum => 1),
        MockTrack->new(id => 557, albumId => 556, url => 'file:///music/Prod/2.flac', title => 'P2', artist => 'Singer 2', album => 'ProdLP', albumArtist => 'Metro Producer', compilation => 0, disc => 1, tracknum => 2),
        MockTrack->new(id => 558, albumId => 556, url => 'file:///music/Prod/3.flac', title => 'P3', artist => 'Singer 3', album => 'ProdLP', albumArtist => 'Metro Producer', compilation => 0, disc => 1, tracknum => 3),
        MockTrack->new(id => 559, albumId => 556, url => 'file:///music/Prod/4.flac', title => 'P4', artist => 'Singer 4', album => 'ProdLP', albumArtist => 'Metro Producer', compilation => 0, disc => 1, tracknum => 4),
    );
    my %aaMeta = map { $_->url => { rating => 80 } } @albumArtistAlb;
    my $resSoloAA = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('aa', \@albumArtistAlb, \%aaMeta, {
        albumMinTracks => 3, excludeCompilations => 1, unratedMode => 'exclude', minRating => 60,
    }, { now => $nowT });
    is($resSoloAA->{ok}, 1, 'v1.6.1 album with explicit role=5 ALBUMARTIST row bypasses multi-artist compilation heuristic');

    # Safe empty callback when no eligible album exists
    my $cbUrls;
    my $emptyState = {
        client       => MockClient->new('alb_cli', 'AlbumPlayer'),
        cb           => sub { my ($c, $u) = @_; $cbUrls = $u; },
        profile      => { playbackMode => 'albums', albumMinTracks => 3, albumFallbackMode => 'off' },
        libraryId    => '',
        seeds        => [$longAlb[0]],
        seedAlbumKey => $sk2,
        albumMode    => 1,
        albumVotes   => {},
        selected     => [],
    };
    Plugins::OmniFlow::Plugin::_finalizeAlbumSelection($emptyState);
    is(ref($cbUrls), 'ARRAY', 'v1.6.0 empty album selection invokes callback with ARRAY');
    is(scalar(@$cbUrls), 0, 'v1.6.0 empty album selection returns 0 URLs safely');

    # Size-neutral match score & multi-seed consensus: 10-track studio album (6 votes, 4 seeds)
    # must beat bloated 24-track Deluxe album (9 votes, 2 seeds).
    my @tightTracks;
    for my $i (1 .. 10) {
        push @tightTracks, MockTrack->new(
            id => 600 + $i, url => "file:///music/Tight/$i.flac",
            title => "Tight$i", artist => 'StudioBand', album => 'TightLP',
            disc => 1, tracknum => $i, genre => 'Rock', secs => 210,
            albumTracks => \@tightTracks,
        );
    }
    my @deluxeTracks;
    for my $i (1 .. 24) {
        push @deluxeTracks, MockTrack->new(
            id => 700 + $i, url => "file:///music/Deluxe/$i.flac",
            title => "Deluxe$i", artist => 'LegacyBand', album => 'DeluxeLP',
            disc => 1, tracknum => $i, genre => 'Rock', secs => 210,
            albumTracks => \@deluxeTracks,
        );
    }
    my %matchVotes;
    my $akTight  = Plugins::OmniFlow::Albums::_albumIdentity($tightTracks[0]);
    my $akDeluxe = Plugins::OmniFlow::Albums::_albumIdentity($deluxeTracks[0]);
    for my $i (0 .. 5) {
        Plugins::OmniFlow::Albums::_recordAlbumVote(\%matchVotes, $akTight, $tightTracks[$i], 85, $sk2, ($i % 4));
    }
    for my $i (0 .. 8) {
        Plugins::OmniFlow::Albums::_recordAlbumVote(\%matchVotes, $akDeluxe, $deluxeTracks[$i], 85, $sk2, ($i % 2));
    }
    is(scalar(keys %{$matchVotes{$akTight}{seedHits}}), 4, 'v1.6.0 _recordAlbumVote tracks 4 unique seed attempt hits');
    my $msTight  = Plugins::OmniFlow::Albums::_computeAlbumMatchScore($matchVotes{$akTight}, 10, \@tightTracks, 5, ['Rock'], 1);
    my $msDeluxe = Plugins::OmniFlow::Albums::_computeAlbumMatchScore($matchVotes{$akDeluxe}, 24, \@deluxeTracks, 5, ['Rock'], 1);
    ok($msTight->{matchScore} > $msDeluxe->{matchScore},
        sprintf('v1.6.0 size-neutral match score favors 6/10 (%.1f) over 9/24 Deluxe (%.1f)', $msTight->{matchScore}, $msDeluxe->{matchScore}));

    my $matchOut;
    my $matchState = {
        client        => MockClient->new('alb_cli2', 'AlbumPlayer2'),
        cb            => sub { my ($c, $u) = @_; $matchOut = $u; },
        profile       => { playbackMode => 'albums', mixSource => 'musicip', albumMinTracks => 3, albumMaxTracks => 25, unratedMode => 'allow', albumFallbackMode => 'off' },
        libraryId     => '',
        seeds         => [@longAlb[0..4]],
        seedAlbumKey  => $sk2,
        albumMode     => 1,
        albumSeedMode => 'album',
        albumVotes    => \%matchVotes,
        selected      => [],
    };
    Plugins::OmniFlow::Plugin::_finalizeAlbumSelection($matchState);
    is(scalar(@$matchOut), 10, 'v1.6.0 _finalizeAlbumSelection selects 10-track TightLP over 24-track DeluxeLP');
    ok((($matchOut->[0] || '') =~ m{/Tight/1\.flac$}) ? 1 : 0, 'v1.6.0 winning album URLs start with TightLP track 1');

    # Round accounting parity: %clientHistory, Live DSTM Feed, runner-ups, and consecutive live cooldowns
    my $albHist = Plugins::OmniFlow::Plugin::_clientHistory()->{'alb_cli2'} || [];
    is(scalar(@$albHist), 10, 'v1.6.0 live album selection records all 10 tracks into %clientHistory');
    my $albFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed('alb_cli2');
    ok($albFeed && ref($albFeed->{rounds}) eq 'ARRAY' && scalar(@{$albFeed->{rounds}}) >= 1, 'v1.6.0 live album selection pushes round to Live DSTM Feed');
    is(scalar(@{$albFeed->{rounds}[0]{selected} || []}), 10, 'v1.6.0 Live DSTM Feed round contains 10 selected album tracks');
    ok((($albFeed->{rounds}[0]{explorationNote} || '') =~ /TightLP/) ? 1 : 0, 'v1.6.0 Live DSTM Feed round records winning album summary');

    # Consecutive live album round with empty playlist queue: TightLP must be blocked via %clientHistory artist/album cooldown
    my @otherTracks;
    for my $i (1 .. 5) {
        push @otherTracks, MockTrack->new(
            id => 800 + $i, url => "file:///music/Other/$i.flac",
            title => "Other$i", artist => 'FreshBand', album => 'OtherLP',
            disc => 1, tracknum => $i, genre => 'Rock', secs => 210,
            albumTracks => \@otherTracks,
        );
    }
    my %round2Votes;
    my $akOther = Plugins::OmniFlow::Albums::_albumIdentity($otherTracks[0]);
    for my $i (0 .. 8) {
        Plugins::OmniFlow::Albums::_recordAlbumVote(\%round2Votes, $akTight, $tightTracks[$i], 95, $sk2, 0);
    }
    for my $i (0 .. 3) {
        Plugins::OmniFlow::Albums::_recordAlbumVote(\%round2Votes, $akOther, $otherTracks[$i], 75, $sk2, 0);
    }
    my $round2Out;
    {
        no warnings 'redefine';
        local *Slim::Player::Playlist::playList = sub { [] };
        Plugins::OmniFlow::Plugin::_finalizeAlbumSelection({
            client        => $matchState->{client},
            cb            => sub { my ($c, $u) = @_; $round2Out = $u; },
            profile       => { playbackMode => 'albums', mixSource => 'musicip', albumMinTracks => 3, albumMaxTracks => 25, artistCooldown => 1, albumCooldown => 2, unratedMode => 'allow', albumFallbackMode => 'off' },
            libraryId     => '',
            seeds         => [$longAlb[0]], # unrelated seed so cooldown MUST come from %clientHistory
            seedAlbumKey  => $sk2,
            albumMode     => 1,
            albumSeedMode => 'single',
            albumVotes    => \%round2Votes,
            selected      => [],
        });
    }
    is(scalar(@$round2Out), 5, 'v1.6.0 consecutive live album round blocks TightLP via %clientHistory cooldown and picks OtherLP');
    ok((($round2Out->[0] || '') =~ m{/Other/1\.flac$}) ? 1 : 0, 'v1.6.0 consecutive live round returns OtherLP track 1');

    # Effective year resolution in _evaluateAlbumEligibility (MusicBrainz first + fail-open pending)
    my $yrRemTrack = MockTrack->new(id => 851, url => 'file:///music/YrAlb/1.flac', title => 'Rem1', artist => 'OldBand', album => 'YrLP', disc => 1, tracknum => 1, year => 2019);
    my $yrRemTrack2 = MockTrack->new(id => 852, url => 'file:///music/YrAlb/2.flac', title => 'Rem2', artist => 'OldBand', album => 'YrLP', disc => 1, tracknum => 2, year => 2019);
    my $yrRemTrack3 = MockTrack->new(id => 853, url => 'file:///music/YrAlb/3.flac', title => 'Rem3', artist => 'OldBand', album => 'YrLP', disc => 1, tracknum => 3, year => 2019);
    my $yrMbKey = Plugins::OmniFlow::Plugin::_getMusicBrainzYearCacheKey($yrRemTrack);
    Plugins::OmniFlow::Plugin::_cacheSet($yrMbKey, { year => 1984 }, 86400);
    my $resMbYr = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('yr', [$yrRemTrack, $yrRemTrack2, $yrRemTrack3], {}, {
        albumMinTracks => 3, minYear => 1980, maxYear => 1989, yearSource => 'musicbrainz_first', unratedMode => 'allow',
    }, { dryRun => 1 });
    is($resMbYr->{ok}, 1, 'v1.6.0 _evaluateAlbumEligibility resolves MusicBrainz original year (1984) instead of remaster tag (2019)');

    # ListenBrainz similar-artists lookup: MusicBrainz WS/2 MBID + Labs algorithm param + no error poisoning
    is(Plugins::OmniFlow::ExternalData::_extractMusicBrainzArtistMbid({ artists => [{ id => '11111111-2222-3333-4444-555555555555' }] }),
        '11111111-2222-3333-4444-555555555555', 'v1.6.0 _extractMusicBrainzArtistMbid extracts valid UUID');
    ok(!defined(Plugins::OmniFlow::ExternalData::_extractListenBrainzSimilarArtists({ error => 'bad params' })),
        'v1.6.0 _extractListenBrainzSimilarArtists rejects error hash so cache is never poisoned');
    my $lbNames = Plugins::OmniFlow::ExternalData::_extractListenBrainzSimilarArtists([
        { name => 'Curtis Mayfield' },
        { artist_name => 'Terry Callier' },
        { name => 'Curtis Mayfield' },
    ]);
    is(scalar(@$lbNames), 2, 'v1.6.0 _extractListenBrainzSimilarArtists extracts & deduplicates artist names');
    {
        no warnings 'redefine';
        my @reqUrls;
        my @reqHeaders;
        my $lbNow = 9_000_000_000;
        local *Time::HiRes::time = sub { return $lbNow; };
        local *Slim::Utils::Timers::setTimer = sub { return 1; };
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            my ($self, $u, @hdrs) = @_;
            push @reqUrls, $u;
            push @reqHeaders, \@hdrs;
            if ($u =~ m{musicbrainz\.org/ws/2/artist}) {
                local $main::NEXT_HTTP_BODY = '{"artists":[{"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","name":"TestAct"}]}';
                $self->{onRes}->(bless { content => $main::NEXT_HTTP_BODY }, 'MockHttpResp') if $self->{onRes};
            }
            elsif ($u =~ m{musicbrainz\.org/ws/2/recording}) {
                local $main::NEXT_HTTP_BODY = '{"first-release-date":"1991-05-01"}';
                $self->{onRes}->(bless { content => $main::NEXT_HTTP_BODY }, 'MockHttpResp') if $self->{onRes};
            }
            elsif ($u =~ m{labs\.api\.listenbrainz\.org/similar-artists/json}) {
                local $main::NEXT_HTTP_BODY = '[{"name":"Kindred Band"}]';
                $self->{onRes}->(bless { content => $main::NEXT_HTTP_BODY }, 'MockHttpResp') if $self->{onRes};
            }
        };
        local *Slim::Networking::SimpleAsyncHTTP::new = sub {
            my ($cls, $onRes, $onErr) = @_;
            return bless { onRes => $onRes, onErr => $onErr }, $cls;
        };
        Plugins::OmniFlow::ExternalData::_queueSimilarArtistsFetch('listenbrainz', 'TestAct');
        is(scalar(@reqUrls), 0, 'v1.6.0 listenbrainz MusicBrainz artist lookup is enqueued into shared rate-limit queue');
        my $mbSharedTr = MockTrack->new(id => 859, url => 'file:///music/YrAlb/q.flac', title => 'QTrack', artist => 'OldBand', album => 'YrLP', year => 0);
        Plugins::OmniFlow::Plugin::_queueMusicBrainzYearFetch($mbSharedTr);
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        ok(($reqUrls[0] || '') =~ m{^https://musicbrainz\.org/ws/2/artist/\?query=.*fmt=json} ? 1 : 0,
            'v1.6.0 listenbrainz similar-artists step 1 resolves MBID via MusicBrainz WS/2 (never ListenBrainz artist_name=)');
        my $mbHdrStr = join(' ', @{$reqHeaders[0] || []});
        ok($mbHdrStr =~ m{User-Agent Lyrion-OmniFlow/\S+ \(https://github\.com/CypherMK/Lyrion-OmniFlow\)},
            'v1.6.0 MusicBrainz User-Agent uses CypherMK/Lyrion-OmniFlow');
        ok(($reqUrls[1] || '') =~ m{^https://labs\.api\.listenbrainz\.org/similar-artists/json\?artist_mbids=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee&algorithm=} ? 1 : 0,
            'v1.6.0 listenbrainz similar-artists step 2 passes required algorithm parameter to Labs API');
        my $lbHdrStr = join(' ', @{$reqHeaders[1] || []});
        ok($lbHdrStr =~ m{User-Agent Lyrion-OmniFlow/\S+ \(https://github\.com/CypherMK/Lyrion-OmniFlow\)},
            'v1.6.0 ListenBrainz User-Agent uses CypherMK/Lyrion-OmniFlow');
        $lbNow += 4;
        Plugins::OmniFlow::Plugin::_processMusicBrainzYearQueue();
        ok(($reqUrls[2] || '') =~ m{^https://musicbrainz\.org/ws/2/recording/\?} ? 1 : 0,
            'v1.6.0 MusicBrainz recording year lookup waits behind shared MusicBrainz rate-limit queue');
        my $cachedSim = Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists('listenbrainz_then_genre', 'TestAct');
        is($cachedSim->[0], 'Kindred Band', 'v1.6.0 listenbrainz similar-artists caches Labs result');
    }

    # SQLite album fallback SQL hardening: CAST(? AS INTEGER), whole-album audio COUNT subquery, and c.namesearch accents
    {
        my @accentTokens = Plugins::OmniFlow::Albums::_artistSearchTokens("\x{00C9}milie Simon");
        ok((grep { $_ eq 'EMILIE SIMON' } @accentTokens) ? 1 : 0,
            'v1.6.0 _artistSearchTokens normalizes decoded Unicode Émilie Simon -> EMILIE SIMON for c.namesearch');
        my @byteTokens = Plugins::OmniFlow::Albums::_artistSearchTokens("Émilie Simon");
        ok((grep { $_ eq 'EMILIE SIMON' } @byteTokens) ? 1 : 0,
            'v1.6.0 _artistSearchTokens normalizes UTF-8 byte Émilie Simon -> EMILIE SIMON for c.namesearch');

        my @sqlQueries;
        my $mockDbh = bless {}, 'MockAlbumFallbackDbh';
        {
            no warnings 'redefine';
            local *MockAlbumFallbackDbh::selectall_arrayref = sub {
                my ($self, $sql, $attr, @binds) = @_;
                push @sqlQueries, { sql => $sql, binds => \@binds };
                return [[1, 'Jazz']] if $sql =~ /FROM genres/;
                return [];
            };
            local *Slim::Schema::dbh = sub { return $mockDbh; };
            my $fbSeed = MockTrack->new(id => 861, url => 'file:///music/Fb/1.flac', title => 'Fb1', artist => 'SeedArt', album => 'SeedAlb', genre => 'Jazz');
            Plugins::OmniFlow::Albums::_collectLocalFallbackAlbums(
                $fbSeed, 'id:42',
                { albumMinTracks => 3, albumMaxTracks => 25, excludeCompilations => 1 },
                '',
                ["Émilie Simon"],
                ['Jazz']
            );
        }
        my ($artQ) = grep { $_->{sql} =~ /contributors c/ } @sqlQueries;
        my ($genQ) = grep { $_->{sql} =~ /genre_track gt/ } @sqlQueries;
        ok($artQ && $artQ->{sql} =~ /t\.album != CAST\(\? AS INTEGER\)/,
            'v1.6.0 similar-artist SQL uses CAST(? AS INTEGER) for seed exclusion');
        ok($artQ && $artQ->{sql} =~ /SELECT COUNT\(\*\) FROM tracks x WHERE x\.album = t\.album AND x\.audio = 1/,
            'v1.6.0 similar-artist SQL counts total album audio tracks via correlated subquery');
        ok($artQ && $artQ->{sql} =~ /BETWEEN CAST\(\? AS INTEGER\) AND CAST\(\? AS INTEGER\)/,
            'v1.6.0 similar-artist SQL casts HAVING min/max track bounds as INTEGER for DBD::SQLite');
        ok($artQ && $artQ->{sql} =~ /c\.namesearch IN \(/,
            'v1.6.0 similar-artist SQL queries c.namesearch alongside LOWER(c.name)');
        ok($genQ && $genQ->{sql} =~ /HAVING \(SELECT COUNT\(\*\) FROM tracks x WHERE x\.album = t\.album AND x\.audio = 1\) BETWEEN CAST\(\? AS INTEGER\) AND CAST\(\? AS INTEGER\)/,
            'v1.6.0 genre fallback SQL uses full-album audio COUNT subquery + CAST(? AS INTEGER)');
        ok($artQ && $artQ->{sql} =~ /tracks_persistent tp ON tp\.urlmd5 = xr\.urlmd5/,
            'v1.6.0 similar-artist SQL pre-filters tracks_persistent rating when ratingSource=lms_persistent');
        ok($genQ && $genQ->{sql} =~ /tracks_persistent tp ON tp\.urlmd5 = xr\.urlmd5/,
            'v1.6.0 genre fallback SQL pre-filters tracks_persistent rating when ratingSource=lms_persistent');
        ok($artQ && $artQ->{sql} !~ /sqlite_master/i,
            'v1.6.0 fallback SQL never relies on sqlite_master (LMS attaches tracks_persistent as persistentdb)');

        # External rating sources (ratings_light / trackstat) must NOT pre-filter tracks_persistent
        for my $extSrc (qw(ratings_light trackstat)) {
            my @extQueries;
            local $main::PREFS{ratingSource} = $extSrc;
            {
                no warnings 'redefine';
                local *MockAlbumFallbackDbh::selectall_arrayref = sub {
                    my ($self, $sql, $attr, @binds) = @_;
                    push @extQueries, { sql => $sql, binds => \@binds };
                    return [[1, 'Jazz']] if $sql =~ /FROM genres/;
                    return [];
                };
                local *Slim::Schema::dbh = sub { return $mockDbh; };
                my $fbSeed2 = MockTrack->new(id => 862, url => 'file:///music/Fb/2.flac', title => 'Fb2', artist => 'SeedArt', album => 'SeedAlb', genre => 'Jazz');
                Plugins::OmniFlow::Albums::_collectLocalFallbackAlbums(
                    $fbSeed2, 'id:42',
                    { albumMinTracks => 3, albumMaxTracks => 25, excludeCompilations => 1, unratedMode => 'exclude', minRating => 60 },
                    '',
                    ["Émilie Simon"],
                    ['Jazz']
                );
            }
            my ($eArtQ) = grep { $_->{sql} =~ /contributors c/ } @extQueries;
            my ($eGenQ) = grep { $_->{sql} =~ /genre_track gt/ } @extQueries;
            ok($eArtQ && $eArtQ->{sql} !~ /tracks_persistent/i,
                "v1.6.0 similar-artist SQL omits tracks_persistent pre-filter when ratingSource=$extSrc");
            ok($eGenQ && $eGenQ->{sql} !~ /tracks_persistent/i,
                "v1.6.0 genre fallback SQL omits tracks_persistent pre-filter when ratingSource=$extSrc");
        }

        # Lazy 25-album fallback loading: must only fetch track rows for the first chunk when it yields a winner
        {
            my @chunkQueries;
            my @lazyTracks;
            my %lazyByUrl;
            for my $aid (1 .. 60) {
                for my $tn (1 .. 3) {
                    my $u = "file:///music/Lazy/$aid/$tn.flac";
                    my $tr = MockTrack->new(
                        id => 10000 + $aid * 10 + $tn, url => $u,
                        title => "L${aid}_$tn", artist => "LazyArt$aid",
                        album => "LazyAlb$aid", disc => 1, tracknum => $tn,
                        secs => 200, year => 2020, genre => 'Jazz',
                    );
                    push @lazyTracks, $tr;
                    $lazyByUrl{$u} = $tr;
                }
            }
            my $lazyDbh = bless {}, 'MockAlbumFallbackDbh';
            no warnings 'redefine';
            local *MockAlbumFallbackDbh::selectall_arrayref = sub {
                my ($self, $sql, $attr, @binds) = @_;
                return [[1, 'Jazz']] if $sql =~ /FROM genres/;
                return [map { [$_] } (1 .. 60)] if $sql =~ /genre_track gt/;
                if ($sql =~ /t\.album IN \(/) {
                    push @chunkQueries, scalar(@binds);
                    my @rows;
                    for my $aid (@binds) {
                        for my $tn (1 .. 3) {
                            push @rows, [$aid, "file:///music/Lazy/$aid/$tn.flac"];
                        }
                    }
                    return \@rows;
                }
                return [];
            };
            local *Slim::Schema::dbh = sub { return $lazyDbh; };
            local *Plugins::OmniFlow::Plugin::_batchFetchTracksByUrl = sub {
                my ($urlsRef) = @_;
                my %res;
                for my $u (@{$urlsRef || []}) {
                    $res{$u} = $lazyByUrl{$u} if exists $lazyByUrl{$u};
                }
                return \%res;
            };
            my $lazySeed = MockTrack->new(id => 9999, url => 'file:///music/LazySeed/1.flac', title => 'LS1', artist => 'SeedArt', album => 'SeedAlb', genre => 'Jazz');
            my $lazyState = {
                albumMode     => 1,
                albumSeedMode => 'single',
                seedAlbumKey  => 'id:999',
                seeds         => [$lazySeed],
                seedUrlSet    => { $lazySeed->url => 1 },
                albumVotes    => {},
                skipStats     => {},
                profile       => {
                    playbackMode      => 'albums',
                    albumFallbackMode => 'genre',
                    albumMinTracks    => 3,
                    albumMaxTracks    => 25,
                    unratedMode       => 'allow',
                    excludeCompilations => 0,
                },
                dryRun        => 1,
                selected      => [],
            };
            Plugins::OmniFlow::Albums::_finalizeAlbumSelection($lazyState);
            is(scalar(@chunkQueries), 1, 'v1.6.0 fallback loads only 1 chunk of 25 albums when first chunk has a winner');
            is($chunkQueries[0] || 0, 25, 'v1.6.0 fallback chunk query binds at most 25 album IDs');
            ok($lazyState->{selected} && scalar(@{$lazyState->{selected}}) == 3,
                'v1.6.0 lazy fallback selects a complete winning album from the first chunk');
        }

        # v1.6.1 COUNT(*) batch pre-filter: oversized compilation must be rejected without calling _getAlbumTracks
        {
            my $getAlbCalls = 0;
            my $cntDbh = bless {}, 'MockAlbumFallbackDbh';
            no warnings 'redefine';
            local *MockAlbumFallbackDbh::selectall_arrayref = sub {
                my ($self, $sql, $attr, @binds) = @_;
                return [[777, 1500]] if $sql =~ /GROUP BY t\.album/;
                return [];
            };
            local *Slim::Schema::dbh = sub { return $cntDbh; };
            local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub {
                $getAlbCalls++;
                return [];
            };
            my $giantSeed = MockTrack->new(id => 9998, url => 'file:///music/GSeed/1.flac', title => 'GS1', artist => 'SeedArt', album => 'SeedAlb', genre => 'Rock');
            my $giantRep  = MockTrack->new(id => 9997, url => 'file:///music/KINK/1.flac', title => 'K1', artist => 'Various', album => 'KINK 1500', genre => 'Rock');
            my $giantState = {
                albumMode     => 1,
                albumSeedMode => 'single',
                seedAlbumKey  => 'id:999',
                seeds         => [$giantSeed],
                seedUrlSet    => { $giantSeed->url => 1 },
                albumVotes    => {
                    'id:777' => {
                        albumKey => 'id:777', title => 'KINK 1500', artist => 'Various',
                        repTrack => $giantRep, votes => 5, scoreSum => 450,
                        seenUrls => { $giantRep->url => 1 }, seedHits => { 0 => 1 }, voteByUrl => { $giantRep->url => 90 },
                    },
                },
                skipStats     => {},
                profile       => {
                    playbackMode      => 'albums',
                    albumFallbackMode => 'off',
                    albumMinTracks    => 3,
                    albumMaxTracks    => 25,
                    unratedMode       => 'allow',
                    excludeCompilations => 0,
                },
                dryRun        => 1,
                selected      => [],
            };
            Plugins::OmniFlow::Albums::_finalizeAlbumSelection($giantState);
            is($getAlbCalls, 0, 'v1.6.1 COUNT(*) pre-filter rejects 1500-track compilation without calling _getAlbumTracks');
            is($giantState->{skipStats}{duration} || 0, 1, 'v1.6.1 COUNT(*) pre-filter records duration rejection');
        }

        # v1.6.1 Album Highlights selection: rating + global popularity + mix vote, intro penalty, order modes
        {
            my @hlTracks = (
                MockTrack->new(id => 1101, url => 'file:///music/HL/01.flac', title => 'Intro',     artist => 'HLArt', album => 'HLAlb', disc => 1, tracknum => 1, secs => 35),
                MockTrack->new(id => 1102, url => 'file:///music/HL/02.flac', title => 'DeepCut',   artist => 'HLArt', album => 'HLAlb', disc => 1, tracknum => 2, secs => 220),
                MockTrack->new(id => 1103, url => 'file:///music/HL/03.flac', title => 'BigHit',    artist => 'HLArt', album => 'HLAlb', disc => 1, tracknum => 3, secs => 240),
                MockTrack->new(id => 1104, url => 'file:///music/HL/04.flac', title => 'FavCut',    artist => 'HLArt', album => 'HLAlb', disc => 1, tracknum => 4, secs => 210),
                MockTrack->new(id => 1105, url => 'file:///music/HL/05.flac', title => 'Filler',    artist => 'HLArt', album => 'HLAlb', disc => 1, tracknum => 5, secs => 195),
            );
            my $hlMeta = {
                'file:///music/HL/01.flac' => { rating => 100 },
                'file:///music/HL/02.flac' => { rating => 60 },
                'file:///music/HL/03.flac' => { rating => 90 },
                'file:///music/HL/04.flac' => { rating => 100 },
                'file:///music/HL/05.flac' => { rating => 40 },
            };
            my %popMap = (
                'BigHit' => 95,
                'FavCut' => 50,
            );
            no warnings 'redefine';
            local *Plugins::OmniFlow::ExternalData::_getTrackPopularityScore = sub {
                my ($tr) = @_;
                my $sc = $popMap{$tr->title} || 0;
                return { score => $sc, source => ($sc ? 'Deezer' : ''), hasAnyData => ($sc ? 1 : 0) };
            };
            my ($pickedAlbumOrder) = Plugins::OmniFlow::Albums::_selectAlbumHighlights(
                \@hlTracks, $hlMeta,
                { albumHighlightsCount => 2, albumHighlightsOrder => 'album_order' },
                { 'file:///music/HL/03.flac' => 90 }
            );
            is(join(',', map { $_->title } @$pickedAlbumOrder), 'BigHit,FavCut',
                'v1.6.1 _selectAlbumHighlights picks top 2 (skipping short intro) in original album order');
            my ($pickedScoreOrder) = Plugins::OmniFlow::Albums::_selectAlbumHighlights(
                \@hlTracks, $hlMeta,
                { albumHighlightsCount => 2, albumHighlightsOrder => 'score' },
                { 'file:///music/HL/03.flac' => 90 }
            );
            is(scalar(@$pickedScoreOrder), 2, 'v1.6.1 _selectAlbumHighlights caps at albumHighlightsCount=2 in score order');
            is($pickedScoreOrder->[0]->title, 'BigHit',
                'v1.6.1 _selectAlbumHighlights places highest combined score first in score order');

            # Per-track minRating and unratedMode enforcement in _selectAlbumHighlights
            {
                my @hlFilterTracks = (
                    MockTrack->new(id => 1111, url => 'file:///music/HLF/01.flac', title => 'RatedLow',    artist => 'HLArt', album => 'HLF', disc => 1, tracknum => 1, secs => 220),
                    MockTrack->new(id => 1112, url => 'file:///music/HLF/02.flac', title => 'UnratedHit',  artist => 'HLArt', album => 'HLF', disc => 1, tracknum => 2, secs => 220),
                    MockTrack->new(id => 1113, url => 'file:///music/HLF/03.flac', title => 'RatedGood',   artist => 'HLArt', album => 'HLF', disc => 1, tracknum => 3, secs => 220),
                    MockTrack->new(id => 1114, url => 'file:///music/HLF/04.flac', title => 'RatedGreat',  artist => 'HLArt', album => 'HLF', disc => 1, tracknum => 4, secs => 220),
                );
                my $hlFilterMeta = {
                    'file:///music/HLF/01.flac' => { rating => 20 },
                    'file:///music/HLF/03.flac' => { rating => 70 },
                    'file:///music/HLF/04.flac' => { rating => 85 },
                };
                my %hlPopMap = ( 'UnratedHit' => 98, 'RatedLow' => 95 );
                local *Plugins::OmniFlow::ExternalData::_getTrackPopularityScore = sub {
                    my ($tr) = @_;
                    my $sc = $hlPopMap{$tr->title} || 0;
                    return { score => $sc, source => ($sc ? 'Deezer' : ''), hasAnyData => ($sc ? 1 : 0) };
                };
                my ($hlStrict2) = Plugins::OmniFlow::Albums::_selectAlbumHighlights(
                    \@hlFilterTracks, $hlFilterMeta,
                    { albumHighlightsCount => 2, albumHighlightsOrder => 'score', minRating => 60, unratedMode => 'exclude' },
                    {}
                );
                is(join(',', map { $_->title } @$hlStrict2), 'RatedGreat,RatedGood',
                    'v1.6.1 _selectAlbumHighlights prefers >=minRating tracks over high-popularity unrated track when unratedMode=exclude');
                my ($hlStrict4) = Plugins::OmniFlow::Albums::_selectAlbumHighlights(
                    \@hlFilterTracks, $hlFilterMeta,
                    { albumHighlightsCount => 4, albumHighlightsOrder => 'score', minRating => 60, unratedMode => 'exclude' },
                    {}
                );
                is(join(',', map { $_->title } @$hlStrict4), 'RatedGreat,RatedGood,UnratedHit',
                    'v1.6.1 _selectAlbumHighlights excludes rated tracks < minRating and uses unrated only as padding');
            }
            my ($amHl) = Plugins::OmniFlow::Albums::_prepareAlbumContext(
                [$hlTracks[0]], { playbackMode => 'album_highlights', mixSource => 'musicip' }
            );
            is($amHl, 1, 'v1.6.1 _prepareAlbumContext activates album mode for album_highlights');

            # Taste blending in _selectAlbumHighlights and _computeAlbumMatchScore
            {
                local *Plugins::OmniFlow::ExternalData::_getTasteScoreDetails = sub {
                    my ($tr) = @_;
                    return { score => ($tr->title eq 'DeepCut' ? 98 : 10), basis => 'track' };
                };
                my ($hlTastePicked, $hlTasteInfo) = Plugins::OmniFlow::Albums::_selectAlbumHighlights(
                    \@hlTracks, {},
                    { albumHighlightsCount => 1, albumHighlightsOrder => 'score', tasteSource => 'listenbrainz', tasteWeight => 100 },
                    {}
                );
                is($hlTastePicked->[0]->title, 'DeepCut',
                    'v1.6.1 _selectAlbumHighlights blends taste score when tasteSource is enabled');
                is($hlTasteInfo->{'file:///music/HL/02.flac'}{taste}, 98,
                    'v1.6.1 _selectAlbumHighlights records taste score in highlight metadata');

                my $msBase = Plugins::OmniFlow::Albums::_computeAlbumMatchScore(
                    { votes => 3, scoreSum => 180, seedHits => { 0 => 1 } }, 4, [$hlTracks[0]], 1, [], 1,
                    { tasteSource => 'off', tasteWeight => 0, popularityMode => 'off' }
                );
                my $msTastePop = Plugins::OmniFlow::Albums::_computeAlbumMatchScore(
                    { votes => 3, scoreSum => 180, seedHits => { 0 => 1 } }, 4, [$hlTracks[1]], 1, [], 1,
                    { tasteSource => 'listenbrainz', tasteWeight => 50, popularityMode => 'prefer' },
                    { popSummary => { albumPop => 92 } }
                );
                ok($msTastePop->{matchScore} > $msBase->{matchScore},
                    'v1.6.1 _computeAlbumMatchScore boosts album score with taste profile and popularityMode=prefer');
            }

            # Bounded background popularity fetching in album_highlights (even with popularityMode=off) and fail-open Hits only
            {
                my @dzQueued;
                my @lfmQueued;
                local *Plugins::OmniFlow::ExternalData::_refreshPopularityCacheIfNeeded = sub { 1 };
                local *Plugins::OmniFlow::ExternalData::_getTrackPopularityScore = sub {
                    my ($tr) = @_;
                    my $sc = $popMap{$tr->title} || 0;
                    return {
                        score      => $sc,
                        source     => ($sc ? 'Deezer' : ''),
                        hasAnyData => ($sc ? 1 : 0),
                        pending    => ($sc ? 0 : 1),
                        needDeezer => ($sc ? 0 : 1),
                        needLastFm => 1,
                    };
                };
                local *Plugins::OmniFlow::ExternalData::_queueDeezerTrackPopularityFetch = sub {
                    my ($tr) = @_;
                    push @dzQueued, $tr->title;
                    return 1;
                };
                local *Plugins::OmniFlow::ExternalData::_queueLastFmArtistPopularityFetch = sub {
                    my ($art) = @_;
                    push @lfmQueued, $art;
                    return 1;
                };
                local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub { \@hlTracks };
                local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub { {} };
                local *Plugins::OmniFlow::Plugin::_recordFinalizedRound = sub { [] };
                my $hlSeed = MockTrack->new(id => 999, url => 'file:///music/Seed/1.flac', title => 'Seed', artist => 'SArt', album => 'SeedLP', genre => 'Rock', secs => 210);
                my $hlQueueState = {
                    client => undef, dryRun => 0, libraryId => '', seedAlbumKey => 'id:999',
                    seeds => [$hlSeed], albumSeedMode => 'single', maxRetries => 1,
                    profile => {
                        playbackMode => 'album_highlights', popularityMode => 'off', popularitySource => 'auto',
                        albumMinTracks => 2, albumMaxTracks => 20, unratedMode => 'allow', albumFallbackMode => 'off',
                        albumHighlightsCount => 2, albumHighlightsOrder => 'score',
                    },
                    albumVotes => {
                        'id:hl' => {
                            albumKey => 'id:hl', title => 'HL', artist => 'HArt', repTrack => $hlTracks[0],
                            votes => 2, scoreSum => 170, seedHits => { 0 => 1 }, voteByUrl => {},
                        },
                    },
                    skipStats => {},
                };
                Plugins::OmniFlow::Albums::_finalizeAlbumSelection($hlQueueState);
                ok(scalar(@dzQueued) >= 1 && scalar(@dzQueued) <= 12,
                    'v1.6.1 album_highlights queues bounded Deezer popularity lookups for uncached winning tracks');
                is(scalar(@lfmQueued), 1,
                    'v1.6.1 album_highlights queues at most 1 Last.fm artist lookup for the winning album');

                @dzQueued = ();
                @lfmQueued = ();
                my $dryHlState = { %$hlQueueState, dryRun => 1, skipStats => {} };
                Plugins::OmniFlow::Albums::_finalizeAlbumSelection($dryHlState);
                is(scalar(@dzQueued) + scalar(@lfmQueued), 0,
                    'v1.6.1 album_highlights skips outbound popularity fetches during dry-run previews');

                # Full Albums popularityMode=only warms multiple winner tracks AND reserves slots for runner-ups
                @dzQueued = ();
                @lfmQueued = ();
                my @win10 = map {
                    MockTrack->new(id => 1200 + $_, url => "file:///music/W10/$_.flac", title => "W$_", artist => 'WArt', album => 'Win10', disc => 1, tracknum => $_, secs => 220)
                } (1 .. 10);
                my @ru5 = map {
                    MockTrack->new(id => 1220 + $_, url => "file:///music/RU5/$_.flac", title => "R$_", artist => 'RArt', album => 'Ru5', disc => 1, tracknum => $_, secs => 220)
                } (1 .. 5);
                local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub {
                    my ($tr) = @_;
                    return ($tr->albumname eq 'Win10') ? \@win10 : \@ru5;
                };
                my $fullOnlyState = {
                    %$hlQueueState,
                    dryRun => 0,
                    selected => undef,
                    skipStats => {},
                    profile => {
                        %{$hlQueueState->{profile}},
                        playbackMode => 'albums',
                        popularityMode => 'only',
                        popularityStrictness => 'normal',
                    },
                    albumVotes => {
                        'id:win10' => {
                            albumKey => 'id:win10', title => 'Win10', artist => 'WArt', repTrack => $win10[0],
                            votes => 4, scoreSum => 360, seedHits => { 0 => 1 }, voteByUrl => {},
                        },
                        'id:ru5' => {
                            albumKey => 'id:ru5', title => 'Ru5', artist => 'RArt', repTrack => $ru5[0],
                            votes => 2, scoreSum => 170, seedHits => { 0 => 1 }, voteByUrl => {},
                        },
                    },
                };
                Plugins::OmniFlow::Albums::_finalizeAlbumSelection($fullOnlyState);
                my $winDzCount = scalar(grep { /^W\d+$/ } @dzQueued);
                my $ruDzCount  = scalar(grep { /^R\d+$/ } @dzQueued);
                ok($winDzCount == 8 && $ruDzCount == 4,
                    "v1.6.1 albums popularityMode=only warms 8 winner tracks and reserves 4 Deezer lookups for runner-ups (got win=$winDzCount, ru=$ruDzCount)");

                # popularityMode=only rejects fully cached obscure album (maxPop < threshold)
                local *Plugins::OmniFlow::ExternalData::_getTrackPopularityScore = sub {
                    return { score => 10, source => 'Deezer', hasAnyData => 1, pending => 0, needDeezer => 0, needLastFm => 0 };
                };
                my $obscState = {
                    %$hlQueueState,
                    dryRun => 1,
                    selected => undef,
                    skipStats => {},
                    profile => {
                        %{$hlQueueState->{profile}},
                        playbackMode => 'albums',
                        popularityMode => 'only',
                        popularityStrictness => 'normal',
                    },
                };
                Plugins::OmniFlow::Albums::_finalizeAlbumSelection($obscState);
                is(scalar(@{$obscState->{selected} || []}), 0,
                    'v1.6.1 albums popularityMode=only rejects fully cached album whose strongest hit is below threshold');
                is($obscState->{skipStats}{notPopular} || 0, 1,
                    'v1.6.1 albums popularityMode=only increments notPopular skip counter');
            }
        }
    }

    # Bliss CLI multi-seed Album Mode: enables full spread-seed rotation regardless of fallbackBehavior
    {
        no warnings 'redefine';
        local $main::PREFS{blissHost} = '127.0.0.1';
        local $main::PREFS{blissPort} = 12000;
        local $Slim::Utils::PluginManager::ENABLED{'Plugins::BlissMixer::Plugin'} = 1;
        my @cliAlbSeeds = map {
            MockTrack->new(id => 870 + $_, url => "file:///music/BAlb/$_.flac", title => "B$_", artist => 'BArt', album => 'BLP', disc => 1, tracknum => $_, secs => 220)
        } (1 .. 3);
        my ($am, $asm, $ak, $eff, $maxR) = Plugins::OmniFlow::Albums::_prepareAlbumContext(
            \@cliAlbSeeds,
            { playbackMode => 'albums', mixSource => 'bliss', fallbackBehavior => 'widen_variety', albumMaxSeedTracks => 5 }
        );
        is($am, 1, 'v1.6.0 Bliss CLI _prepareAlbumContext activates album mode');
        is($asm, 'album', 'v1.6.0 Bliss CLI _prepareAlbumContext detects multi-seed album');
        is($maxR, 3, 'v1.6.0 Bliss CLI _prepareAlbumContext sets maxRetries = scalar(@seeds) when using local BlissMixer CLI');

        my $rotState = {
            albumMode => 1, albumSeedMode => 'album',
            profile => { fallbackBehavior => 'widen_variety' },
            seeds => \@cliAlbSeeds, attempt => 1,
        };
        my $pickedSecond = Plugins::OmniFlow::Plugin::_pickSeedForAttempt($rotState);
        is($pickedSecond->title, 'B2', 'v1.6.0 _pickSeedForAttempt rotates spread album seeds even when fallbackBehavior=widen_variety');
    }

    # Review fixes: multi-seed consensus through _handleMusicIpResponse, consecutive album detection,
    # word-boundary keyword exclusions, dry-run cache-only similar artists, and LIMIT 100 SQL fallback.
    {
        # 1. End-to-end consensus via _handleMusicIpResponse (5 seeds returning the same 3 tracks -> seedHits=5)
        my @cSeeds = map {
            MockTrack->new(id => 900 + $_, url => "file:///music/SeedAlb/S$_.flac", title => "S$_", artist => 'SArt', album => 'SeedAlb', disc => 1, tracknum => $_, secs => 220, rating => 80)
        } (1 .. 5);
        my @cTracks = map {
            MockTrack->new(id => 910 + $_, url => "file:///music/ConsLP/C$_.flac", title => "C$_", artist => 'CArt', album => 'ConsLP', disc => 1, tracknum => $_, secs => 220, rating => 80)
        } (1 .. 3);
        local %main::TRACKS_BY_URL = (%main::TRACKS_BY_URL, map { $_->url => $_ } (@cSeeds, @cTracks));
        my %seedSet = map { $_->url => 1 } @cSeeds;
        my %seenSet = %seedSet;
        my $consState = {
            client        => MockClient->new(id => 'cons-player'),
            cb            => sub {},
            finalized     => 0,
            profile       => { playbackMode => 'albums', minRating => 60, unratedMode => 'exclude', mixSource => 'musicip', albumMinTracks => 3, albumMaxTracks => 25 },
            libraryId     => '',
            seeds         => \@cSeeds,
            seedUrlSet    => \%seedSet,
            seenUrls      => \%seenSet,
            albumMode     => 1,
            albumSeedMode => 'album',
            seedAlbumKey  => Plugins::OmniFlow::Albums::_albumIdentity($cSeeds[0]),
            albumVotes    => {},
            attempt       => 0,
            maxRetries    => 5,
            wanted        => 1,
            selected      => [],
            fallbackUnrated => [],
            skipStats     => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, year => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, cooldown => 0, genreCooldown => 0 },
        };
        my $respBody = join("\n",
            '/music/SeedAlb/S1.flac',
            '/music/ConsLP/C1.flac',
            '/music/ConsLP/C1.flac',
            '/music/ConsLP/C2.flac',
            '/music/ConsLP/C3.flac'
        );
        no warnings 'redefine';
        local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub { };
        for my $i (1 .. 5) {
            $consState->{attempt} = $i;
            Plugins::OmniFlow::MixSource::MusicIP::_handleMusicIpResponse($consState, $cSeeds[$i - 1], $respBody);
        }
        my $consAk = Plugins::OmniFlow::Albums::_albumIdentity($cTracks[0]);
        is(scalar(keys %{$consState->{albumVotes}{$consAk}{seedHits} || {}}), 5,
            'v1.6.0 _handleMusicIpResponse preserves cross-seed album consensus (seedHits=5)');
        is($consState->{skipStats}{dups}, 10,
            'v1.6.0 _handleMusicIpResponse skips seed URL and intra-response duplicate on each of 5 attempts');

        # 2. Consecutive album detection: [A1, X, A2] -> single; [A1, A2, X] -> album
        my $trA1 = MockTrack->new(id => 921, url => 'file:///music/SeqA/1.flac', title => 'A1', artist => 'ArtA', album => 'SeqA', disc => 1, tracknum => 1, secs => 200);
        my $trA2 = MockTrack->new(id => 922, url => 'file:///music/SeqA/2.flac', title => 'A2', artist => 'ArtA', album => 'SeqA', disc => 1, tracknum => 2, secs => 200);
        my $trX1 = MockTrack->new(id => 923, url => 'file:///music/SeqX/1.flac', title => 'X1', artist => 'ArtX', album => 'SeqX', disc => 1, tracknum => 1, secs => 200);
        my ($gapMode) = Plugins::OmniFlow::Albums::_detectPlayedSeeds([$trA1, $trX1, $trA2], 20);
        my ($seqMode) = Plugins::OmniFlow::Albums::_detectPlayedSeeds([$trA1, $trA2, $trX1], 20);
        is($gapMode, 'single', 'v1.6.0 _detectPlayedSeeds stays single when same-album tracks are not consecutive');
        is($seqMode, 'album', 'v1.6.0 _detectPlayedSeeds enters album mode when latest tracks are consecutive');

        # 3. Word-boundary keyword exclusions
        my $kwProf = { excludedTitleKeywords => 'live, demo' };
        my $trAlive = MockTrack->new(id => 931, url => 'file:///music/Alive/1.flac', title => 'Alive', artist => 'Band', album => 'Deliver', secs => 200);
        my $trLive  = MockTrack->new(id => 932, url => 'file:///music/Live/1.flac', title => 'Anthem (Live)', artist => 'Band', album => 'Show', secs => 200);
        my $trDemol = MockTrack->new(id => 933, url => 'file:///music/Demol/1.flac', title => 'Demolition', artist => 'Band', album => 'Noise', secs => 200);
        my $trDemo  = MockTrack->new(id => 934, url => 'file:///music/Demo/1.flac', title => 'Sketch - Demo', artist => 'Band', album => 'Tape', secs => 200);
        is(Plugins::OmniFlow::Filters::_isExcludedTrack($trAlive, $trAlive->url, $kwProf), 0, 'v1.6.0 keyword live does not match Alive/Deliver');
        is(Plugins::OmniFlow::Filters::_isExcludedTrack($trLive, $trLive->url, $kwProf), 1, 'v1.6.0 keyword live matches (Live)');
        is(Plugins::OmniFlow::Filters::_isExcludedTrack($trDemol, $trDemol->url, $kwProf), 0, 'v1.6.0 keyword demo does not match Demolition');
        is(Plugins::OmniFlow::Filters::_isExcludedTrack($trDemo, $trDemo->url, $kwProf), 1, 'v1.6.0 keyword demo matches - Demo');

        # 4. Dry-run _getCachedSimilarArtists returns cached entry without queueing outbound fetch
        my $queuedFetch = 0;
        local *Plugins::OmniFlow::ExternalData::_queueSimilarArtistsFetch = sub { $queuedFetch++; };
        local *Plugins::OmniFlow::ExternalData::_cacheGet = sub {
            my ($k) = @_;
            return ['Cached Twin'] if $k eq 'sim_artists_lastfm_test artist';
            return undef;
        };
        my $drySim = Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists('auto_then_genre', 'Test Artist', 1);
        is($drySim->[0] || '', 'Cached Twin', 'v1.6.0 dry-run _getCachedSimilarArtists reuses cached similar artists');
        is($queuedFetch, 0, 'v1.6.0 dry-run _getCachedSimilarArtists never queues outbound HTTP fetches');

        # 5. Single-seed album scoring & MusicIP size=150 expansion
        my @popHitsTracks = map {
            MockTrack->new(id => 940 + $_, url => "file:///music/PopHits/$_.flac", title => "P$_", artist => "Art$_", album => 'Top40CD', genre => 'Pop', secs => 210)
        } (1 .. 19);
        my @metalTracks = map {
            MockTrack->new(id => 960 + $_, url => "file:///music/MetalLP/$_.flac", title => "M$_", artist => 'MetalBand', album => 'MetalLP', genre => 'Metal', secs => 240)
        } (1 .. 10);
        my $msOneVotePop = Plugins::OmniFlow::Albums::_computeAlbumMatchScore(
            { votes => 1, scoreSum => 98, seedHits => { 0 => 1 } },
            19, \@popHitsTracks, 1, ['Metal'], 1,
            { popularityMode => 'prefer', tasteSource => 'off' },
            { popSummary => { albumPop => 85 } }
        );
        my $msMultiMetal = Plugins::OmniFlow::Albums::_computeAlbumMatchScore(
            { votes => 3, scoreSum => 246, seedHits => { 0 => 1 } },
            10, \@metalTracks, 1, ['Metal'], 1,
            { popularityMode => 'prefer', tasteSource => 'off' },
            { popSummary => { albumPop => 40 } }
        );
        ok($msMultiMetal->{matchScore} > $msOneVotePop->{matchScore},
            sprintf('v1.6.1 single-seed genre-matched 3-vote studio album (%.1f) beats 1-vote high-pop mismatch (%.1f)', $msMultiMetal->{matchScore}, $msOneVotePop->{matchScore}));

        local $main::LAST_HTTP_GET_URL = undef;
        local *Slim::Networking::SimpleAsyncHTTP::get = sub {
            my ($self, $url) = @_;
            $main::LAST_HTTP_GET_URL = $url;
            return 1;
        };
        my $singleAlbMipState = {
            client        => MockClient->new('mip_alb_single'),
            cb            => sub {},
            profile       => { mixSource => 'musicip', playbackMode => 'albums', mixSize => 50, style => 140, variety => 2 },
            libraryId     => '',
            libraryViewSize => 0,
            seeds         => [$metalTracks[0]],
            albumMode     => 1,
            albumSeedMode => 'single',
            attempt       => 0,
            maxRetries    => 1,
            wanted        => 1,
            selected      => [],
            triedSeeds    => {},
            skipStats     => {},
        };
        Plugins::OmniFlow::MixSource::MusicIP::_fetchMusicIpMix($singleAlbMipState);
        ok(defined $main::LAST_HTTP_GET_URL && $main::LAST_HTTP_GET_URL =~ /&size=150\b/,
            'v1.6.1 single-seed MusicIP albumMode expands mixSize=50 request to size=150');
    }

    # v1.6.2: Artist Hits & Deep Cuts (weighted consensus, homonym local overlap check, small-artist safe fallback, Track-Mode similar artists)
    {
        # 1. Weighted consensus keeps Top-N strict and respects weights LB=1.0, DZ=1.0, LFM=0.9
        my $consRes = Plugins::OmniFlow::ExternalData::_computeConsensusArtistRanks([
            { label => 'ListenBrainz', weight => 1.0, map => { 'track a' => 1, 'track b' => 2, 'track c' => 3 } },
            { label => 'Deezer',       weight => 1.0, map => { 'track d' => 1, 'track e' => 2, 'track a' => 3 } },
            { label => 'Last.fm',      weight => 0.9, map => { 'track a' => 1, 'track d' => 2, 'track f' => 3 } },
        ]);
        is($consRes->{ranks}{'track a'}, 1, 'v1.6.2 Weighted consensus rankings place cross-source consensus hit at #1');
        my $top2Count = scalar grep { $consRes->{ranks}{$_} <= 2 } keys %{$consRes->{ranks}};
        is($top2Count, 2, 'v1.6.2 Weighted consensus rankings cap Top-2 strictly at 2 tracks');

        # 2. ListenBrainz & Deezer extractors + homonym overlap check
        my $lbParsed = Plugins::OmniFlow::ExternalData::_extractListenBrainzTopRecordings([
            { recording_name => 'Low Cut', total_listen_count => 10, total_user_count => 5, release_name => 'B-Sides' },
            { recording_name => 'Big Hit', total_listen_count => 9000, total_user_count => 1200, release_name => 'Selling England' },
        ]);
        is($lbParsed->{ranks}{'big hit'}, 1, 'v1.6.2 ListenBrainz top recordings sorts by listen count (#1 Big Hit)');
        is($lbParsed->{ranks}{'low cut'}, 2, 'v1.6.2 ListenBrainz top recordings puts lower count at #2');

        my $dzParsed = Plugins::OmniFlow::ExternalData::_extractDeezerArtistTop({
            data => [
                { title => 'Secondary', rank => 100000, album => { title => 'Other' } },
                { title => 'Signature', rank => 950000, album => { title => 'Duke' } },
            ],
        });
        is($dzParsed->{ranks}{'signature'}, 1, 'v1.6.2 Deezer artist top sorts by rank descending');

        my $wrongOverlap = Plugins::OmniFlow::ExternalData::_countLocalOverlap(
            { 'wrong rap song' => 1 }, { 'wrong mixtape' => 1 },
            { titles => { 'firth of fifth' => 1 }, albums => { 'selling england' => 1 } }
        );
        my $rightOverlap = Plugins::OmniFlow::ExternalData::_countLocalOverlap(
            $lbParsed->{ranks}, $lbParsed->{albums},
            { titles => { 'firth of fifth' => 1 }, albums => { 'selling england' => 1 } }
        );
        ok($wrongOverlap == 0 && $rightOverlap >= 1, 'v1.6.2 homonym local overlap check rejects unrelated namesake and accepts matching local album/title');

        # 3. Cold cache fail-open, confirmed small/unknown artist Tier 1 safe fallback, and stop_strict guard
        {
            no warnings 'redefine';
            my %mockCache;
            $mockCache{'lb_topranks_known band'}     = { 'hit one' => 1, 'hit two' => 2, 'deep four' => 4, 'deep six' => 6 };
            $mockCache{'deezer_topranks_known band'} = { 'hit one' => 1, 'hit two' => 2, 'deep four' => 4, 'deep six' => 6 };
            $mockCache{'lb_topranks_small band'}     = {}; # Confirmed absent from ListenBrainz
            $mockCache{'deezer_topranks_small band'} = {}; # Confirmed absent from Deezer

            local *Plugins::OmniFlow::ExternalData::_cacheGet = sub { return $mockCache{$_[0]}; };
            local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub {
                return {
                    'file:///music/AF/1.flac' => { rating => 90, playCount => 5 },
                    'file:///music/AF/2.flac' => { rating => 90, playCount => 15 },
                    'file:///music/AF/3.flac' => { rating => 90, playCount => 25 },
                    'file:///music/AF/4.flac' => { rating => 90, playCount => 12 },
                };
            };
            local *Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists = sub { return []; };

            my $afSeed  = MockTrack->new(id => 1300, url => 'file:///music/AF/seed.flac', title => 'Seed', artist => 'SeedBand', album => 'SeedLP', genre => 'Rock', secs => 220);
            my $afHit   = MockTrack->new(id => 1301, url => 'file:///music/AF/1.flac', title => 'Hit One', artist => 'Known Band', album => 'KnownLP', genre => 'Rock', secs => 220);
            my $afDeep  = MockTrack->new(id => 1302, url => 'file:///music/AF/2.flac', title => 'Deep Six', artist => 'Known Band', album => 'KnownLP', genre => 'Rock', secs => 220);
            my $afSmall = MockTrack->new(id => 1303, url => 'file:///music/AF/3.flac', title => 'Local Gem', artist => 'Small Band', album => 'SmallLP', genre => 'Rock', secs => 220);
            my $afCold  = MockTrack->new(id => 1304, url => 'file:///music/AF/4.flac', title => 'Cold Track', artist => 'Uncached Band', album => 'ColdLP', genre => 'Rock', secs => 220);
            local %main::TRACKS_BY_URL = (
                %main::TRACKS_BY_URL,
                map { $_->url => $_ } ($afSeed, $afHit, $afDeep, $afSmall, $afCold)
            );

            local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub {};
            my $mkCands = sub {
                return [ map { { lmsPath => $_->url, url => $_->url, track => $_ } } @_ ];
            };

            # Cold cache defers behind verified Top-N hits, and still falls back safely when no hits exist
            my $coldState = {
                client => MockClient->new('af_cold'), cb => sub {}, finalized => 0, dryRun => 1,
                attempt => 0, maxRetries => 1,
                profile => { artistTrackFocus => 'artist_hits', artistTopLimit => 2, popularitySource => 'auto', minRating => 60, unratedMode => 'exclude', mixGenre => 0, fallbackBehavior => 'retry_next_seed' },
                seeds => [$afSeed], seenUrls => { $afSeed->url => 1 }, wanted => 1, selected => [], fallbackUnrated => [],
                skipStats => { lines => 0, dups => 0, notInDb => 0, artistFocus => 0 },
            };
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($coldState, $afSeed, $mkCands->($afCold, $afHit), 'MusicIP');
            is($coldState->{selected}[0]->title, 'Hit One', 'v1.6.2 artist_hits prefers verified Top-N hit over cold uncached track in same batch');

            my $coldFallbackState = {
                client => MockClient->new('af_cold_fb'), cb => sub {}, finalized => 0, dryRun => 1,
                attempt => 0, maxRetries => 1,
                profile => { artistTrackFocus => 'artist_hits', artistTopLimit => 2, popularitySource => 'auto', minRating => 60, unratedMode => 'exclude', mixGenre => 0, fallbackBehavior => 'retry_next_seed' },
                seeds => [$afSeed], seenUrls => { $afSeed->url => 1 }, wanted => 1, selected => [], fallbackUnrated => [],
                skipStats => { lines => 0, dups => 0, notInDb => 0, artistFocus => 0 },
            };
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($coldFallbackState, $afSeed, $mkCands->($afCold), 'MusicIP');
            is(scalar(@{$coldFallbackState->{selected}}), 0, 'v1.6.2 artist_hits defers cold uncached track before retrying or falling back');
            Plugins::OmniFlow::Plugin::_applyTrackModeFocusAndSimilarFallback($coldFallbackState);
            is($coldFallbackState->{selected}[0]->title, 'Cold Track', 'v1.6.2 artist_hits falls back safely to cold uncached track when no verified hits exist');

            # Known Hit beats Deferred Deep Cut & Small Artist; when only Small Artist + Deep Cut exist, Small Artist wins Tier 2 safe fallback ahead of Tier 3 non-hit
            my $fbHitsState = {
                client => MockClient->new('af_fb'), cb => sub {}, finalized => 0, dryRun => 1,
                attempt => 0, maxRetries => 1,
                profile => { artistTrackFocus => 'artist_hits', artistTopLimit => 2, popularitySource => 'auto', minRating => 60, unratedMode => 'exclude', mixGenre => 0, fallbackBehavior => 'retry_next_seed' },
                seeds => [$afSeed], seenUrls => { $afSeed->url => 1 }, wanted => 2, selected => [], fallbackUnrated => [],
                skipStats => { lines => 0, dups => 0, notInDb => 0, artistFocus => 0 },
            };
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($fbHitsState, $afSeed, $mkCands->($afDeep, $afSmall), 'MusicIP');
            is(scalar(@{$fbHitsState->{selected}}), 0, 'v1.6.2 artist_hits defers Deep Cut & Small Artist before fallback');
            Plugins::OmniFlow::Plugin::_applyTrackModeFocusAndSimilarFallback($fbHitsState);
            is($fbHitsState->{selected}[0]->title, 'Local Gem', 'v1.6.2 artist_hits Tier 2 safe fallback picks small/unknown artist before non-hit deep cut');
            is($fbHitsState->{selected}[1]->title, 'Deep Six', 'v1.6.2 artist_hits Tier 3 safe fallback fills remaining slot with closest rank');

            # stop_strict blocks safe fallback
            my $strictFocusState = {
                client => MockClient->new('af_strict'), cb => sub {}, finalized => 0, dryRun => 1,
                attempt => 0, maxRetries => 1,
                profile => { artistTrackFocus => 'deep_cuts', artistTopLimit => 2, popularitySource => 'auto', minRating => 60, unratedMode => 'exclude', mixGenre => 0, fallbackBehavior => 'stop_strict' },
                seeds => [$afSeed], seenUrls => { $afSeed->url => 1 }, wanted => 1, selected => [], fallbackUnrated => [],
                skipStats => { lines => 0, dups => 0, notInDb => 0, artistFocus => 0 },
            };
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($strictFocusState, $afSeed, $mkCands->($afHit), 'MusicIP');
            Plugins::OmniFlow::Plugin::_applyTrackModeFocusAndSimilarFallback($strictFocusState);
            is(scalar(@{$strictFocusState->{selected}}), 0, 'v1.6.2 stop_strict prevents deferred Artist Focus fallback');

            # Deep Cuts: similar-artist fallback strictly honors focus mode and deferred Top-N ranks least-famous hit (#2) before #1
            my $afSimHit  = MockTrack->new(id => 1305, url => 'file:///music/AF/sim1.flac', title => 'Sim Hit', artist => 'Sim Band', album => 'SimLP', genre => 'Rock', secs => 220);
            my $afSimDeep = MockTrack->new(id => 1306, url => 'file:///music/AF/sim2.flac', title => 'Sim Deep', artist => 'Sim Band', album => 'SimLP', genre => 'Rock', secs => 220);
            my $afHitTwo  = MockTrack->new(id => 1307, url => 'file:///music/AF/hit2.flac', title => 'Hit Two', artist => 'Known Band', album => 'KnownLP', genre => 'Rock', secs => 220);
            $mockCache{'lb_topranks_sim band'}     = { 'sim hit' => 1, 'sim hit two' => 2, 'sim mid' => 3, 'sim deep' => 8 };
            $mockCache{'deezer_topranks_sim band'} = { 'sim hit' => 1, 'sim hit two' => 2, 'sim mid' => 3, 'sim deep' => 8 };
            local %main::TRACKS_BY_URL = (
                %main::TRACKS_BY_URL,
                $afSimHit->url  => $afSimHit,
                $afSimDeep->url => $afSimDeep,
                $afHitTwo->url  => $afHitTwo,
            );
            local $main::USE_MOCK_DBH = 0;
            local *Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists = sub { return ['Sim Band']; };
            no warnings 'once';
            local *Slim::Schema::search = sub {
                my @pool = ($afSimHit, $afSimDeep);
                my $idx = 0;
                return bless { nextCb => sub { return $pool[$idx++]; } }, 'MockSearchIter';
            };
            {
                package MockSearchIter;
                sub next { return $_[0]{nextCb}->(); }
            }
            local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub {
                return {
                    'file:///music/AF/1.flac'    => { rating => 90, playCount => 5 },
                    'file:///music/AF/hit2.flac' => { rating => 90, playCount => 5 },
                    'file:///music/AF/sim1.flac' => { rating => 90, playCount => 5 },
                    'file:///music/AF/sim2.flac' => { rating => 90, playCount => 5 },
                };
            };
            my $deepSimState = {
                client => MockClient->new('af_sim'), cb => sub {}, finalized => 0, dryRun => 1,
                attempt => 0, maxRetries => 1,
                profile => { artistTrackFocus => 'deep_cuts', artistTopLimit => 2, popularitySource => 'auto', minRating => 60, unratedMode => 'exclude', mixGenre => 0, fallbackBehavior => 'retry_next_seed' },
                seeds => [$afSeed], seenUrls => { $afSeed->url => 1 }, wanted => 2, selected => [], fallbackUnrated => [],
                skipStats => { lines => 0, dups => 0, notInDb => 0, artistFocus => 0 },
            };
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks($deepSimState, $afSeed, $mkCands->($afHit, $afHitTwo), 'MusicIP');
            Plugins::OmniFlow::Plugin::_applyTrackModeFocusAndSimilarFallback($deepSimState);
            is($deepSimState->{selected}[0]->title, 'Sim Deep', 'v1.6.2 Deep Cuts prioritizes similar-artist deep cut over deferred Top-N hits');
            is($deepSimState->{selected}[1]->title, 'Hit Two', 'v1.6.2 Deep Cuts safe fallback ranks #2 hit ahead of #1 hit');
        }

        # 4. Deezer Sonia-style homonym rejection & ListenBrainz 401 token/cooldown handling
        {
            my $dzCands = Plugins::OmniFlow::ExternalData::_extractDeezerArtistCandidates({
                data => [
                    { id => 15273901, name => 'SONIA LIEBING', nb_fan => 23644 },
                    { id => 16321,    name => 'Sonia',         nb_fan => 4034 },
                ],
            }, 'sonia');
            is($dzCands->[0]{id}, 16321, 'v1.6.2 Deezer candidate extraction prefers exact match (Sonia #16321) over higher-fan prefix match');

            no warnings 'redefine';
            Plugins::OmniFlow::ExternalData::resetLastFmKeyState();
            my %lbCache;
            local *Plugins::OmniFlow::ExternalData::_cacheGet = sub { return $lbCache{$_[0]}; };
            local *Plugins::OmniFlow::ExternalData::_cacheSet = sub { $lbCache{$_[0]} = $_[1]; };
            local *Plugins::OmniFlow::ExternalData::_getLocalArtistSampleData = sub {
                return { mbid => '153c9281-268f-4cf3-8938-f512dad05eff', titles => { 'black hole sun' => 1 }, albums => { 'superunknown' => 1 } };
            };
            my @gotAuthHeaders;
            my $simulate401 = 1;
            local *Slim::Networking::SimpleAsyncHTTP::new = sub {
                my ($class, $cb, $ecb, $params) = @_;
                return bless { cb => $cb, ecb => $ecb }, 'MockLbAuthHttp';
            };
            {
                package MockLb401Resp;
                sub code { return $_[0]{code}; }
                package MockLb200Resp;
                sub content { return $_[0]{content}; }
                package MockLbAuthHttp;
                sub get {
                    my ($self, $url, %hdrs) = @_;
                    push @gotAuthHeaders, ($hdrs{'Authorization'} || '');
                    if ($simulate401) {
                        $self->{ecb}->($self, '401 UNAUTHORIZED', bless({ code => 401 }, 'MockLb401Resp'));
                    }
                    else {
                        $self->{cb}->(bless({ content => '[{"recording_name":"Black Hole Sun","total_listen_count":5000}]' }, 'MockLb200Resp'));
                    }
                }
            }
            local $main::PREFS{listenbrainzToken} = '';
            my $queued1 = Plugins::OmniFlow::ExternalData::_queueListenBrainzArtistTopFetch('Soundgarden');
            is($queued1, 1, 'v1.6.2 ListenBrainz anonymous artist-top attempts initial fetch');
            ok(ref $lbCache{'lb_topranks_soundgarden'} eq 'HASH' && !%{$lbCache{'lb_topranks_soundgarden'}}, 'v1.6.2 ListenBrainz 401 without token caches empty fallback so pending clears');
            my $queued2 = Plugins::OmniFlow::ExternalData::_queueListenBrainzArtistTopFetch('Dog Eat Dog');
            is($queued2, 0, 'v1.6.2 ListenBrainz 401 triggers 30m anonymous cooldown to stop spamming 401/MBID lookups');

            Plugins::OmniFlow::ExternalData::resetLastFmKeyState();
            $simulate401 = 0;
            delete $lbCache{'lb_topranks_soundgarden'};
            local $main::PREFS{listenbrainzToken} = 'lb-user-secret-token';
            my $queuedWithTok = Plugins::OmniFlow::ExternalData::_queueListenBrainzArtistTopFetch('Soundgarden');
            is($queuedWithTok, 1, 'v1.6.2 ListenBrainz artist-top queues normally when user token is configured');
            is($gotAuthHeaders[-1], 'Token lb-user-secret-token', 'v1.6.2 ListenBrainz sends Authorization Token header when listenbrainzToken is set');
            is($lbCache{'lb_topranks_soundgarden'}{'black hole sun'}, 1, 'v1.6.2 ListenBrainz caches top tracks cleanly with valid user token');

            # Multi-homonym Deezer search rejects unrelated namesake with 0 local overlap
            my $multiHomonyms = Plugins::OmniFlow::ExternalData::_extractDeezerArtistCandidates({
                data => [
                    { id => 16321,    name => 'Sonia', nb_fan => 4034 },
                    { id => 15273901, name => 'Sonia', nb_fan => 23644 },
                ],
            }, 'sonia');
            is(scalar(@$multiHomonyms), 2, 'v1.6.2 Deezer extracts multiple exact homonyms for probe verification');

            # Ampersand vs 'and' equivalence in artist lookup ("Echo & the Bunnymen" vs "Echo and the Bunnymen")
            my $ampCands = Plugins::OmniFlow::ExternalData::_extractDeezerArtistCandidates({
                data => [
                    { id => 300756711, name => 'Echo',                  nb_fan => 12 },
                    { id => 166763,    name => 'Echo and the Bunnymen', nb_fan => 213690 },
                ],
            }, 'echo & the bunnymen');
            is(scalar(@$ampCands), 1, 'v1.6.2 Deezer ignores partial prefix Echo when Echo and the Bunnymen matches');
            is($ampCands->[0]{id}, 166763, 'v1.6.2 Deezer matches & and and equivalently');
        }

        # 5. v1.6.2 Artist Highlights playbackMode (queues Top-N tracks of one winning artist together)
        {
            no warnings 'redefine';
            my $ahSeed = MockTrack->new(id => 700, url => 'file:///music/AH/seed.flac', title => 'Seed Song', artist => 'Seed Artist', album => 'Seed LP', secs => 210);
            my $ah1    = MockTrack->new(id => 701, url => 'file:///music/AH/1.flac', title => 'Big Hit One', artist => 'Queen', album => 'Greatest', secs => 210);
            my $ah2    = MockTrack->new(id => 702, url => 'file:///music/AH/2.flac', title => 'Big Hit Two', artist => 'Queen', album => 'Greatest', secs => 220);
            my $ah2Lv  = MockTrack->new(id => 703, url => 'file:///music/AH/2live.flac', title => 'Big Hit Two (Live at Wembley)', artist => 'Queen', album => 'Live LP', secs => 240);
            my $ah3    = MockTrack->new(id => 704, url => 'file:///music/AH/3.flac', title => 'Big Hit Three', artist => 'Queen', album => 'News', secs => 200);
            my $ahDeep = MockTrack->new(id => 705, url => 'file:///music/AH/deep.flac', title => 'Album Cut', artist => 'Queen', album => 'Sheer', secs => 230);
            my $ahOther = MockTrack->new(id => 706, url => 'file:///music/AH/other.flac', title => 'Other Song', artist => 'Genesis', album => 'Duke', secs => 240);
            for my $tr ($ahSeed, $ah1, $ah2, $ah2Lv, $ah3, $ahDeep, $ahOther) {
                $main::TRACKS_BY_URL{$tr->url} = $tr;
            }

            local *Plugins::OmniFlow::ExternalData::_getArtistTrackRank = sub {
                my ($tr, $prof, $dr) = @_;
                my $artist = $tr->artistName || '';
                my $title  = $tr->title || '';
                my $topN   = ($prof && defined $prof->{artistTopLimit}) ? int($prof->{artistTopLimit}) : 5;
                return { rank => 1, inTopN => (1 <= $topN ? 1 : 0), artistKnown => 1, pending => 0, source => 'Deezer', needLb => 0, needDz => 0, needLfm => 0 } if $artist eq 'Queen' && $title eq 'Big Hit One';
                return { rank => 2, inTopN => (2 <= $topN ? 1 : 0), artistKnown => 1, pending => 0, source => 'Deezer', needLb => 0, needDz => 0, needLfm => 0 } if $artist eq 'Queen' && $title =~ /^Big Hit Two/;
                return { rank => 3, inTopN => (3 <= $topN ? 1 : 0), artistKnown => 1, pending => 0, source => 'Deezer', needLb => 0, needDz => 0, needLfm => 0 } if $artist eq 'Queen' && $title eq 'Big Hit Three';
                return { rank => undef, inTopN => 0, artistKnown => 1, pending => 0, source => 'Deezer', needLb => 0, needDz => 0, needLfm => 0 } if $artist eq 'Queen';
                return { rank => 1, inTopN => (1 <= $topN ? 1 : 0), artistKnown => 1, pending => 0, source => 'Deezer', needLb => 0, needDz => 0, needLfm => 0 } if $artist eq 'Genesis';
                return { rank => undef, inTopN => 0, artistKnown => 0, pending => 0, source => '', needLb => 0, needDz => 0, needLfm => 0 };
            };
            my %ahMeta = (
                'file:///music/AH/1.flac'     => { rating => 90, playCount => 5 },
                'file:///music/AH/2.flac'     => { rating => 85, playCount => 4 },
                'file:///music/AH/2live.flac' => { rating => 80, playCount => 1 },
                'file:///music/AH/3.flac'     => { rating => 80, playCount => 3 },
                'file:///music/AH/deep.flac'  => { rating => 80, playCount => 2 },
                'file:///music/AH/other.flac' => { rating => 75, playCount => 2 },
            );
            local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub {
                return \%ahMeta;
            };
            local *Slim::Schema::dbh = sub { return undef; };
            local *Slim::Player::Playlist::playList = sub { return []; };
            local *Slim::Schema::search = sub {
                my @pool = ($ah1, $ah2, $ah2Lv, $ah3, $ahDeep, $ahOther);
                my $idx = 0;
                return bless { nextCb => sub { return $pool[$idx++]; } }, 'MockAhSearchIter';
            };
            {
                package MockAhSearchIter;
                sub next { return $_[0]{nextCb}->(); }
            }

            my $ahClient = MockClient->new('artist_hl_c1');
            my $ahDone = 0;
            my $ahState = {
                client => $ahClient,
                cb => sub { $ahDone++; },
                finalized => 0,
                dryRun => 0,
                artistHighlightsMode => 1,
                artistVotes => {},
                seedArtistKeys => { 'seed artist' => 1 },
                seedArtists => { 'seed artist' => 1 },
                profile => {
                    playbackMode => 'artist_highlights',
                    artistTrackFocus => 'artist_hits',
                    artistTopLimit => 3,
                    artistCooldown => 1,
                    popularitySource => 'auto',
                    minRating => 60,
                    unratedMode => 'exclude',
                    dedupeSongVersions => 1,
                    mixGenre => 0,
                },
                seeds => [$ahSeed],
                seenUrls => { $ahSeed->url => 1 },
                selected => [],
                fallbackUnrated => [],
                skipStats => { lines => 0, dups => 0, notInDb => 0, artistFocus => 0 },
            };
            Plugins::OmniFlow::Albums::_collectArtistHighlightVotes($ahState, [
                { track => $ah1, score => 92, rankIdx => 0 },
                { track => $ah3, score => 88, rankIdx => 1 },
                { track => $ahOther, score => 82, rankIdx => 2 },
            ]);
            is(scalar(keys %{$ahState->{artistVotes}}), 2, 'v1.6.2 _collectArtistHighlightVotes aggregates candidate artists excluding seed');

            my ($selHitsTracks) = Plugins::OmniFlow::Albums::_selectArtistHighlights(
                [$ah1, $ah2, $ah2Lv, $ah3, $ahDeep],
                \%ahMeta,
                $ahState->{profile},
                $ahState->{artistVotes}{'queen'}{voteByUrl},
                1
            );
            is(scalar(@$selHitsTracks), 3, 'v1.6.2 _selectArtistHighlights queues Top 3 tracks and dedupes live version');
            is(join(',', map { $_->title } @$selHitsTracks), 'Big Hit One,Big Hit Two,Big Hit Three', 'v1.6.2 _selectArtistHighlights orders Top 3 tracks #1..#3');

            my ($selDeepTracks) = Plugins::OmniFlow::Albums::_selectArtistHighlights(
                [$ah1, $ah2, $ah3, $ahDeep],
                \%ahMeta,
                { playbackMode => 'artist_highlights', artistTrackFocus => 'deep_cuts', artistTopLimit => 3 },
                $ahState->{artistVotes}{'queen'}{voteByUrl},
                1
            );
            is($selDeepTracks->[0]->title, 'Album Cut', 'v1.6.2 _selectArtistHighlights supports deep_cuts focus inside Top-N');

            Plugins::OmniFlow::Albums::_finalizeArtistHighlightsSelection($ahState);
            is($ahDone, 1, 'v1.6.2 _finalizeArtistHighlightsSelection invokes completion callback once');
            is(scalar(@{$ahState->{selected}}), 3, 'v1.6.2 _finalizeArtistHighlightsSelection pushes winning artist Top 3 together');
            is(join(',', map { $_->title } @{$ahState->{selected}}), 'Big Hit One,Big Hit Two,Big Hit Three', 'v1.6.2 _finalizeArtistHighlightsSelection keeps Top 1..3 of Queen together');

            # Round 2 with artistCooldown=2 rotates away from Queen (in clientHistory behind Seed Artist) to Genesis
            my $ahState2 = {
                %$ahState,
                profile => { %{$ahState->{profile}}, artistCooldown => 2 },
                cb => sub {},
                finalized => 0,
                selected => [],
                fallbackUnrated => [],
                artistVotes => {},
            };
            Plugins::OmniFlow::Albums::_collectArtistHighlightVotes($ahState2, [
                { track => $ah1, score => 95, rankIdx => 0 },
                { track => $ahOther, score => 80, rankIdx => 1 },
            ]);
            Plugins::OmniFlow::Albums::_finalizeArtistHighlightsSelection($ahState2);
            is($ahState2->{selected}[0]->artistName, 'Genesis', 'v1.6.2 _finalizeArtistHighlightsSelection respects artistCooldown on subsequent round');

            # Regression checks for v1.6.2 pre-tag review:
            # 1) _getLocalTracksForArtist must NOT use ORDER BY RANDOM() or low LIMIT 200
            my @capturedSql;
            my $bigDbh = bless {}, 'MockArtistSqlDbh';
            {
                no warnings 'redefine';
                local *MockArtistSqlDbh::selectall_arrayref = sub {
                    my ($self, $sql, $attr, @binds) = @_;
                    push @capturedSql, { sql => $sql, binds => \@binds };
                    return [];
                };
                local *Slim::Schema::dbh = sub { return $bigDbh; };
                Plugins::OmniFlow::Albums::_getLocalTracksForArtist('Queen', '', { excludeCompilations => 0 });
            }
            is(scalar(@capturedSql), 1, 'review-fix _getLocalTracksForArtist issues 1 SQL query');
            ok($capturedSql[0]{sql} !~ /ORDER\s+BY\s+RANDOM\(\)/i, 'review-fix _getLocalTracksForArtist omits ORDER BY RANDOM()');
            my ($lim) = ($capturedSql[0]{sql} =~ /LIMIT\s+(\d+)/i);
            ok(defined $lim && $lim >= 2000, 'review-fix _getLocalTracksForArtist uses high LIMIT (>= 2000)');

            # 2) _collectTrackModeSimilarArtists queries per artist and does not starve artist #2 when artist #1 has 250 tracks
            my @simQueries;
            my %simTracksByArtist;
            for my $i (1 .. 250) {
                my $u = "file:///music/BigArtist/$i.flac";
                my $t = MockTrack->new(id => 7000 + $i, url => $u, title => "Big $i", artist => 'Big Artist');
                $simTracksByArtist{'big artist'} ||= [];
                push @{$simTracksByArtist{'big artist'}}, $t;
            }
            my $a2t = MockTrack->new(id => 7999, url => 'file:///music/SecondArtist/hit.flac', title => 'Second Hit', artist => 'Second Artist');
            $simTracksByArtist{'second artist'} = [$a2t];
            {
                no warnings 'redefine';
                local *Slim::Schema::dbh = sub { return $bigDbh; };
                local *Plugins::OmniFlow::Plugin::_getCachedSimilarArtists = sub {
                    return ['Big Artist', 'Second Artist'];
                };
                local *Plugins::OmniFlow::Albums::_getLocalTracksForArtist = sub {
                    my ($art) = @_;
                    push @simQueries, $art;
                    return $simTracksByArtist{lc($art)} || [];
                };
                local *Plugins::OmniFlow::Plugin::_batchFetchPersistentMeta = sub { return {}; };
                local *Plugins::OmniFlow::Plugin::_getArtistTrackRank = sub {
                    my ($tr) = @_;
                    if (($tr->artistName || '') eq 'Second Artist') {
                        return { artistKnown => 1, inTopN => 1, rank => 1, totalSources => 1, source => 'deezer', needLb => 0, needDz => 0, needLfm => 0 };
                    }
                    return { artistKnown => 1, inTopN => 0, rank => undef, totalSources => 1, source => 'deezer', needLb => 0, needDz => 0, needLfm => 0 };
                };
                my $simState = {
                    client => $ahClient,
                    dryRun => 1,
                    wanted => 1,
                    selected => [],
                    seenUrls => {},
                    seeds => [ MockTrack->new(id => 6999, url => 'file:///music/Seed/s.flac', title => 'S', artist => 'Seed Artist') ],
                    profile => {
                        artistTrackFocus => 'artist_hits',
                        artistTopLimit => 5,
                        unratedMode => 'allow',
                        minRating => 0,
                        trackRepeatDays => 0,
                    },
                    skipStats => {},
                };
                my $addedSim = Plugins::OmniFlow::Plugin::_collectTrackModeSimilarArtists($simState);
                is(scalar(@simQueries), 2, 'review-fix _collectTrackModeSimilarArtists queries each similar artist separately');
                is($addedSim, 1, 'review-fix _collectTrackModeSimilarArtists picks hit from artist #2 despite artist #1 having 250 tracks');
                is($simState->{selected}[0] ? $simState->{selected}[0]->artistName : '', 'Second Artist', 'review-fix _collectTrackModeSimilarArtists does not starve artist #2');
            }

            # 3) ExternalData recursive probe closures must pass $self explicitly (no circular self-capture leak)
            my $extPath = dirname(__FILE__) . '/../OmniFlow/ExternalData.pm';
            my $extCode = '';
            if (open my $efh, '<', $extPath) {
                local $/;
                $extCode = <$efh>;
                close $efh;
            }
            ok(length($extCode) > 0, 'review-fix ExternalData.pm loaded for closure leak check');
            ok(scalar($extCode =~ /my\s+\$probeTopCandidate\s*=\s*sub\s*\{\s*my\s*\(\$self,\s*\$cands/), 'review-fix probeTopCandidate uses explicit $self without forward self-capture');
            ok(scalar($extCode =~ /my\s+\$probeLbMbids\s*=\s*sub\s*\{\s*my\s*\(\$self,\s*\$mbids/), 'review-fix probeLbMbids uses explicit $self without forward self-capture');
            ok(scalar($extCode !~ /\$probeTopCandidate->\(\$cands/), 'review-fix probeTopCandidate has no self-capturing recursive call');
            ok(scalar($extCode !~ /\$probeLbMbids->\(\$mbids/), 'review-fix probeLbMbids has no self-capturing recursive call');

        }
    }
}

# 4) Per-round consensus cache avoids recomputing artist consensus for every track of the same artist
{
    my $consCalls = 0;
    my $origCompute = \&Plugins::OmniFlow::ExternalData::_computeConsensusArtistRanks;
    my $ccProfile = { popularitySource => 'deezer', artistTopLimit => 5 };
    my $cc1 = MockTrack->new(id => 8101, url => 'file:///music/CacheArt/1.flac', title => 'Hit One', artist => 'Cache Artist');
    my $cc2 = MockTrack->new(id => 8102, url => 'file:///music/CacheArt/2.flac', title => 'Deep Two', artist => 'Cache Artist');
    my $cc3 = MockTrack->new(id => 8103, url => 'file:///music/CacheArt/3.flac', title => 'Hit Three', artist => 'Cache Artist');
    no warnings 'redefine';
    local *Plugins::OmniFlow::ExternalData::_computeConsensusArtistRanks = sub {
        $consCalls++;
        return $origCompute->(@_);
    };
    Plugins::OmniFlow::Plugin::_cacheSet('deezer_topranks_cache artist', { 'hit one' => 1, 'hit three' => 3, 'deep two' => 12 }, 3600);
    my %round1Cache;
    my $r1 = Plugins::OmniFlow::ExternalData::_getArtistTrackRank($cc1, $ccProfile, 1, \%round1Cache);
    my $r2 = Plugins::OmniFlow::ExternalData::_getArtistTrackRank($cc2, $ccProfile, 1, \%round1Cache);
    my $r3 = Plugins::OmniFlow::ExternalData::_getArtistTrackRank($cc3, $ccProfile, 1, \%round1Cache);
    is($consCalls, 1, 'review-fix _getArtistTrackRank computes consensus only once per artist per round');
    ok($r1->{inTopN} && !$r2->{inTopN} && $r3->{inTopN}, 'review-fix cached consensus still resolves per-track ranks accurately');

    # Fresh round cache picks up newly cached data immediately
    Plugins::OmniFlow::Plugin::_cacheSet('deezer_topranks_cache artist', { 'hit one' => 1, 'deep two' => 2, 'hit three' => 3 }, 3600);
    my %round2Cache;
    my $r2New = Plugins::OmniFlow::ExternalData::_getArtistTrackRank($cc2, $ccProfile, 1, \%round2Cache);
    is($consCalls, 2, 'review-fix fresh per-round cache recomputes consensus in next round');
    ok($r2New->{inTopN}, 'review-fix fresh per-round cache picks up newly cached track rank');
}

# 5) Material Skin profile switcher menu: active checkmark, go action, _index/_quantity support, confirmation textarea
{
    my $op = Slim::Utils::Prefs::preferences('plugin.omniflow');
    my $keepProfiles = $op->get('profilesJson');
    $op->set('profilesJson', '[{"id":"default","name":"Default Flow"},{"id":"focus","name":"Focus"}]');
    my $mc = MockClient->new('prof_switch_mat');
    my $dp = Slim::Utils::Prefs::preferences('plugin.dontstopthemusic')->client($mc);
    $dp->set('provider', 'PLUGIN_OMNIFLOW_PROFILE_DEFAULT');
    {
        package MockCliReqMat;
        sub client            { $_[0]->{client} }
        sub getParam          { $_[0]->{params}{$_[1]} }
        sub addResult         { $_[0]->{results}{$_[1]} = $_[2]; }
        sub setResultLoopHash { $_[0]->{loops}{$_[1]}[$_[2]] = $_[3]; }
        sub setStatusDone     { $_[0]->{status} = 'done'; }
        sub setStatusBadParams { $_[0]->{status} = 'bad_params'; }
    }
    my $profReq = bless { client => $mc, params => { _index => 0, _quantity => 25 }, results => {}, loops => {} }, 'MockCliReqMat';
    Plugins::OmniFlow::Plugin::_cliProfiles($profReq);
    my $pLoop = $profReq->{loops}{item_loop} || [];
    ok(scalar(@$pLoop) >= 2, 'profile switcher returns profile items');
    my $activeItem;
    my $otherItem;
    for my $it (@$pLoop) {
        if ($it->{radio}) { $activeItem = $it; }
        elsif (($it->{actions}{go}{cmd}[2] || '') ne 'off' && !$otherItem) { $otherItem = $it; }
    }
    ok($activeItem && index($activeItem->{text}, "\x{2713}") == 0, 'profile switcher prefixes active profile with checkmark');
    ok($activeItem && ref $activeItem->{actions}{go} eq 'HASH' && ($activeItem->{actions}{go}{cmd}[1] || '') eq 'setprofile', 'profile switcher uses actions.go for Material Skin');

    my $switchReq = bless { client => $mc, params => { _profileId => 'off', _index => 0, _quantity => 100 }, results => {}, loops => {} }, 'MockCliReqMat';
    Plugins::OmniFlow::Plugin::_cliSetProfile($switchReq);
    is($switchReq->{results}{status}, 'ok', 'cliSetProfile accepts _profileId with _index/_quantity');
    ok(defined $switchReq->{results}{message} && length $switchReq->{results}{message}, 'cliSetProfile returns confirmation message');
    is(scalar(@{$switchReq->{loops}{item_loop} || []}), 1, 'cliSetProfile emits confirmation textarea item_loop for Material Skin');
    is($dp->get('provider'), 0, 'cliSetProfile off disables DSTM provider');

    # Re-enable default profile via cliSetProfile
    my $onReq = bless { client => $mc, params => { _profileId => 'default', _index => 0, _quantity => 100 }, results => {}, loops => {} }, 'MockCliReqMat';
    Plugins::OmniFlow::Plugin::_cliSetProfile($onReq);
    is($onReq->{results}{status}, 'ok', 'cliSetProfile switches back to default profile');
    is($dp->get('provider'), 'PLUGIN_OMNIFLOW_PROFILE_DEFAULT', 'cliSetProfile restores default DSTM provider token');
    $op->set('profilesJson', $keepProfiles);
}

# 6) albumsToAdd queues multiple distinct albums (preferring distinct artists) and multiple artist highlight blocks
{
    my $maClient = MockClient->new('multi_alb_c1');
    my $a1t1 = MockTrack->new(id => 9101, url => 'file:///music/MA/A1/1.flac', title => 'A1 T1', artist => 'Artist Alpha', album_id => 910, album => 'Alpha One', rating => 80, secs => 200);
    my $a1t2 = MockTrack->new(id => 9102, url => 'file:///music/MA/A1/2.flac', title => 'A1 T2', artist => 'Artist Alpha', album_id => 910, album => 'Alpha One', rating => 80, secs => 200);
    my $a1b1 = MockTrack->new(id => 9111, url => 'file:///music/MA/A1B/1.flac', title => 'A1B T1', artist => 'Artist Alpha', album_id => 911, album => 'Alpha Two', rating => 80, secs => 200);
    my $a1b2 = MockTrack->new(id => 9112, url => 'file:///music/MA/A1B/2.flac', title => 'A1B T2', artist => 'Artist Alpha', album_id => 911, album => 'Alpha Two', rating => 80, secs => 200);
    my $a2t1 = MockTrack->new(id => 9121, url => 'file:///music/MA/A2/1.flac', title => 'A2 T1', artist => 'Artist Beta', album_id => 912, album => 'Beta One', rating => 80, secs => 200);
    my $a2t2 = MockTrack->new(id => 9122, url => 'file:///music/MA/A2/2.flac', title => 'A2 T2', artist => 'Artist Beta', album_id => 912, album => 'Beta One', rating => 80, secs => 200);
    my $mSeed = MockTrack->new(id => 9199, url => 'file:///music/MA/Seed/1.flac', title => 'Seed', artist => 'Seed Band', album_id => 919, album => 'Seed Alb', rating => 80, secs => 200);
    my %maAlbums = (
        $a1t1->url => [$a1t1, $a1t2],
        $a1b1->url => [$a1b1, $a1b2],
        $a2t1->url => [$a2t1, $a2t2],
    );
    my $maState = {
        client     => $maClient,
        dryRun     => 1,
        seeds      => [$mSeed],
        seedAlbumKey => 'id:919',
        profile    => {
            playbackMode => 'albums',
            albumsToAdd  => 2,
            albumMinTracks => 2,
            albumMaxTracks => 25,
            minRating => 0,
            unratedMode => 'allow',
            albumFallbackMode => 'off',
            popularityMode => 'off',
            tasteSource => 'off',
        },
        skipStats  => {},
        albumVotes => {
            'id:910' => { albumKey => 'id:910', title => 'Alpha One', artist => 'Artist Alpha', repTrack => $a1t1, votes => 3, scoreSum => 290, maxScore => 98, seedHits => { 0 => 1 }, voteByUrl => { $a1t1->url => 98, $a1t2->url => 96 } },
            'id:911' => { albumKey => 'id:911', title => 'Alpha Two', artist => 'Artist Alpha', repTrack => $a1b1, votes => 3, scoreSum => 280, maxScore => 95, seedHits => { 0 => 1 }, voteByUrl => { $a1b1->url => 95, $a1b2->url => 93 } },
            'id:912' => { albumKey => 'id:912', title => 'Beta One',  artist => 'Artist Beta',  repTrack => $a2t1, votes => 2, scoreSum => 170, maxScore => 88, seedHits => { 0 => 1 }, voteByUrl => { $a2t1->url => 88, $a2t2->url => 82 } },
        },
        cb => sub {},
        finalized => 0,
        selected => [],
    };
    {
        no warnings 'redefine';
        local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub {
            my ($tr) = @_;
            return $maAlbums{$tr->url} || [];
        };
        local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub { return {}; };
        local *Slim::Player::Playlist::playList = sub { return []; };
        Plugins::OmniFlow::Albums::_finalizeAlbumSelection($maState);
    }
    my %pickedAlbs = map { ($_->albumname => 1) } @{$maState->{selected}};
    is(scalar(@{$maState->{selected}}), 4, 'albumsToAdd=2 queues 2 complete albums (4 tracks)');
    ok($pickedAlbs{'Alpha One'} && $pickedAlbs{'Beta One'} && !$pickedAlbs{'Alpha Two'}, 'albumsToAdd=2 prefers distinct artists across the batch');
}

# 7) Top 5 alternative albums & whole-album live replacement (upcoming, current, multi-album, shuffle guard, CLI/HTTP)
{
    local $OmniFlow::TestMocks::MOCK_WEBUI = 1;
    local @main::PROTECTED_URIS = ();
    local %main::REGISTERED_PAGES = ();
    Plugins::OmniFlow::Plugin->initPlugin();
    ok(scalar(grep { $_ =~ m{live/replace-album\.json$} } @main::PROTECTED_URIS) > 0, 'initPlugin registers CSRF protection on live/replace-album.json');

    my $raClient = MockClient->new('rep_alb_c1');
    local @main::CLIENTS = ($raClient);
    my $raSeed = MockTrack->new(id => 9500, url => 'file:///music/RA/Seed/1.flac', title => 'Seed', artist => 'Seed Band', album_id => 950, album => 'Seed Alb', rating => 80, secs => 200);
    my $raA1 = MockTrack->new(id => 9511, url => 'file:///music/RA/A/1.flac', title => 'A1', artist => 'Alpha', album_id => 951, album => 'Alb A', rating => 80, secs => 200);
    my $raA2 = MockTrack->new(id => 9512, url => 'file:///music/RA/A/2.flac', title => 'A2', artist => 'Alpha', album_id => 951, album => 'Alb A', rating => 80, secs => 200);
    my $raB1 = MockTrack->new(id => 9521, url => 'file:///music/RA/B/1.flac', title => 'B1', artist => 'Beta', album_id => 952, album => 'Alb B', rating => 80, secs => 200);
    my $raB2 = MockTrack->new(id => 9522, url => 'file:///music/RA/B/2.flac', title => 'B2', artist => 'Beta', album_id => 952, album => 'Alb B', rating => 80, secs => 200);
    my $raC1 = MockTrack->new(id => 9531, url => 'file:///music/RA/C/1.flac', title => 'C1', artist => 'Gamma', album_id => 953, album => 'Alb C', rating => 80, secs => 200);
    my $raC2 = MockTrack->new(id => 9532, url => 'file:///music/RA/C/2.flac', title => 'C2', artist => 'Gamma', album_id => 953, album => 'Alb C', rating => 80, secs => 200);
    my $raC3 = MockTrack->new(id => 9533, url => 'file:///music/RA/C/3.flac', title => 'C3', artist => 'Gamma', album_id => 953, album => 'Alb C', rating => 80, secs => 200);
    my $raTail = MockTrack->new(id => 9599, url => 'file:///music/RA/Tail/1.flac', title => 'Tail', artist => 'Tail Band', album_id => 959, album => 'Tail Alb', rating => 80, secs => 200);
    for my $t ($raSeed, $raA1, $raA2, $raB1, $raB2, $raC1, $raC2, $raC3, $raTail) {
        $main::TRACKS_BY_URL{$t->url} = $t;
    }

    my %raMap = (
        $raA1->url => [$raA1, $raA2],
        $raB1->url => [$raB1, $raB2],
        $raC1->url => [$raC1, $raC2, $raC3],
    );
    my $raState = {
        client     => $raClient,
        dryRun     => 0,
        seeds      => [$raSeed],
        seedAlbumKey => 'id:950',
        profile    => {
            id             => 'alb_swap_prof',
            name           => 'Album Swap',
            playbackMode   => 'albums',
            albumsToAdd    => 2,
            albumMinTracks => 2,
            albumMaxTracks => 25,
            minRating      => 0,
            unratedMode    => 'allow',
            albumFallbackMode => 'off',
            popularityMode => 'off',
            tasteSource    => 'off',
        },
        skipStats  => {},
        albumVotes => {
            'id:951' => { albumKey => 'id:951', title => 'Alb A', artist => 'Alpha', repTrack => $raA1, votes => 3, scoreSum => 290, maxScore => 98, seedHits => { 0 => 1 }, voteByUrl => { $raA1->url => 98, $raA2->url => 96 } },
            'id:952' => { albumKey => 'id:952', title => 'Alb B', artist => 'Beta',  repTrack => $raB1, votes => 3, scoreSum => 270, maxScore => 92, seedHits => { 0 => 1 }, voteByUrl => { $raB1->url => 92, $raB2->url => 88 } },
            'id:953' => { albumKey => 'id:953', title => 'Alb C', artist => 'Gamma', repTrack => $raC1, votes => 2, scoreSum => 170, maxScore => 86, seedHits => { 0 => 1 }, voteByUrl => { $raC1->url => 86, $raC2->url => 82, $raC3->url => 80 } },
        },
        cb => sub {},
        finalized => 0,
        selected => [],
    };
    {
        no warnings 'redefine';
        local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub {
            my ($tr) = @_;
            return $raMap{$tr->url} || [];
        };
        local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub { return {}; };
        local *Slim::Player::Playlist::playList = sub { return []; };
        Plugins::OmniFlow::Albums::_finalizeAlbumSelection($raState);
    }
    is(scalar(@{$raState->{selectedAlbumBlocks} || []}), 2, 'albumRunnerUps records 2 selectedAlbumBlocks for albumsToAdd=2');
    is(scalar(@{$raState->{albumRunnerUps} || []}), 1, 'albumRunnerUps stores runner-up album excluding picked albums');
    is(scalar(@{$raState->{albumRunnerUps}[0]{tracks} || []}), 3, 'albumRunnerUps preserves full 3-track list for Alb C');

    my $raFeed = Plugins::OmniFlow::Plugin::getLiveDstmFeed($raClient->id);
    my $raRound = $raFeed->{rounds}[0];
    ok($raRound && $raRound->{albumMode} == 1, 'live round sets albumMode=1 for album mode');
    is(scalar(@{$raRound->{selectedAlbums} || []}), 2, 'live round exposes 2 selectedAlbums');
    is(scalar(@{$raRound->{topAlbumCandidates} || []}), 1, 'live round exposes topAlbumCandidates');
    is(scalar(@{$raRound->{topAlbumCandidates}[0]{tracks} || []}), 3, 'topAlbumCandidates includes full track list');

    # Test Material Skin / CLI Top 5 menu shows alternative albums and target selector for 2 albums
    my $raReqTop = bless { client => $raClient, params => { _token => "$raRound->{seq}", _index => 0, _quantity => 25 }, results => {}, loops => {} }, 'MockCliReqMat';
    Plugins::OmniFlow::Plugin::_cliTop5($raReqTop);
    my $raTopItems = $raReqTop->{loops}{item_loop} || [];
    is(scalar(@$raTopItems), 2, 'cliTop5 prompts which album to replace when 2 albums are in the round');
    ok(scalar(($raTopItems->[1]{text} || '') =~ /Alb B/), 'cliTop5 lists album #2 as selectable target');

    # Swap upcoming album #2 (Alb B: 2 tracks) with Alb C (3 tracks), keeping Seed, Alb A, and Tail intact
    local $main::SYNC_PLAYLIST_ON_EXECUTE = 1;
    local @main::PLAYLIST_ITEMS = ($raSeed, $raA1, $raA2, $raB1, $raB2, $raTail);
    local $main::CURRENT_SONG = $raSeed;
    local $main::MOCK_SHUFFLE_MODE = 0;
    local @main::EXECUTED_COMMANDS = ();
    my $swapRes = Plugins::OmniFlow::Plugin::replaceLiveDstmAlbum({
        player            => $raClient->id,
        seq               => $raRound->{seq},
        albumIndex        => 1,
        candidateAlbumKey => 'id:953',
    });
    is($swapRes->{status}, 'ok', 'replaceLiveDstmAlbum returns ok for upcoming album #2');
    is($swapRes->{replacedAlbum}, 1, 'replaceLiveDstmAlbum sets replacedAlbum=1');
    is(
        join(',', map { $_->title } @main::PLAYLIST_ITEMS),
        'Seed,A1,A2,C1,C2,C3,Tail',
        'replaceLiveDstmAlbum replaces whole Alb B block with full 3-track Alb C in-place'
    );
    is($swapRes->{rounds}[0]{selectedAlbums}[0]{title}, 'Alb A', 'replaceLiveDstmAlbum leaves album #1 untouched');
    is($swapRes->{rounds}[0]{selectedAlbums}[1]{title}, 'Alb C', 'replaceLiveDstmAlbum updates selectedAlbums[1] to Alb C');
    is($swapRes->{rounds}[0]{topAlbumCandidates}[0]{title}, 'Alb B', 'replaceLiveDstmAlbum puts old Alb B back into topAlbumCandidates');

    # Shuffle enabled must fail closed
    {
        local $main::MOCK_SHUFFLE_MODE = 1;
        my $shErr = Plugins::OmniFlow::Plugin::replaceLiveDstmAlbum({
            player            => $raClient->id,
            seq               => $raRound->{seq},
            albumIndex        => 1,
            candidateAlbumKey => 'id:952',
        });
        is($shErr->{error}, 'shuffle_enabled', 'replaceLiveDstmAlbum blocks replacement when shuffle is enabled');
    }

    # Currently playing album: playing C2 inside [Seed, A1, A2, C1, C2, C3, Tail], swap Alb C -> Alb B
    {
        local $main::CURRENT_SONG = $raC2;
        my $swapCur = Plugins::OmniFlow::Plugin::replaceLiveDstmAlbum({
            player            => $raClient->id,
            seq               => $raRound->{seq},
            albumIndex        => 1,
            candidateAlbumKey => 'id:952',
        });
        is($swapCur->{status}, 'ok', 'replaceLiveDstmAlbum succeeds when swapped album is currently playing');
        is(
            join(',', map { $_->title } @main::PLAYLIST_ITEMS),
            'Seed,A1,A2,B1,B2,Tail',
            'replaceLiveDstmAlbum removes all old tracks (before and after current) and inserts new album'
        );
        is($main::CURRENT_SONG ? $main::CURRENT_SONG->title : '', 'B1', 'replaceLiveDstmAlbum switches playback to track 1 of the new album');
    }

    # CLI replacealbum idempotent double-tap check on already-swapped Alb B
    my $raTokB = Plugins::OmniFlow::Plugin::_shortUrlToken($raB1->url);
    my $raReqIdem = bless { client => $raClient, params => { _token => "$raRound->{seq}_1_$raTokB", _index => 0, _quantity => 25 }, results => {}, loops => {} }, 'MockCliReqMat';
    Plugins::OmniFlow::Plugin::_cliReplaceAlbum($raReqIdem);
    is($raReqIdem->{results}{status}, 'ok', 'cliReplaceAlbum handles double-tap on already-swapped album cleanly');
    is($raReqIdem->{results}{alreadyReplaced}, 1, 'cliReplaceAlbum marks alreadyReplaced=1 on double-tap');

    # Earlier AND later duplicate tracks outside the upcoming album block must remain untouched (contiguous block wins)
    {
        local @main::PLAYLIST_ITEMS = ($raB1, $raSeed, $raA1, $raA2, $raB1, $raB2, $raTail, $raB2);
        local $main::CURRENT_SONG = $raSeed;
        my $swapDup = Plugins::OmniFlow::Plugin::replaceLiveDstmAlbum({
            player            => $raClient->id,
            seq               => $raRound->{seq},
            albumIndex        => 1,
            candidateAlbumKey => 'id:953',
        });
        is($swapDup->{status}, 'ok', 'replaceLiveDstmAlbum succeeds when album tracks also appear earlier and later in queue');
        is(
            join(',', map { $_->title } @main::PLAYLIST_ITEMS),
            'B1,Seed,A1,A2,C1,C2,C3,Tail,B2',
            'replaceLiveDstmAlbum preserves stray duplicates both before and after and replaces only the contiguous album block'
        );
    }
}

# v1.6.3 review hardening: Test Profile Album Mode, batching, retry caps, fallback ranking, unrated ratio, cooldown keys, and tracknum=0 sorting
{
    no warnings 'redefine';

    # 1. _sortAlbumTracks pushes tracknum=0/untagged after numbered tracks
    my $stT1 = MockTrack->new(id => 9601, url => 'file:///music/Sort/1.flac', title => 'First', artist => 'SortArt', album => 'SortLP', disc => 1, tracknum => 1);
    my $stT2 = MockTrack->new(id => 9602, url => 'file:///music/Sort/2.flac', title => 'Second', artist => 'SortArt', album => 'SortLP', disc => 1, tracknum => 2);
    my $stT0 = MockTrack->new(id => 9603, url => 'file:///music/Sort/0.flac', title => 'Bonus Untagged', artist => 'SortArt', album => 'SortLP', disc => 1, tracknum => 0);
    my @sortedZeroLast = Plugins::OmniFlow::Albums::_sortAlbumTracks([$stT0, $stT2, $stT1]);
    is(join(',', map { $_->title } @sortedZeroLast), 'First,Second,Bonus Untagged',
        'v1.6.3 _sortAlbumTracks sorts tracknum=0 after numbered tracks');

    # 2. Composite albumCooldown ("artist|album") avoids Greatest Hits collisions & artistCooldown scans all tracks (VA)
    my $ghQueen = [
        MockTrack->new(id => 9611, url => 'file:///music/GH/Q1.flac', title => 'Q1', artist => 'Queen', album => 'Greatest Hits', disc => 1, tracknum => 1, rating => 80),
        MockTrack->new(id => 9612, url => 'file:///music/GH/Q2.flac', title => 'Q2', artist => 'Queen', album => 'Greatest Hits', disc => 1, tracknum => 2, rating => 80),
        MockTrack->new(id => 9613, url => 'file:///music/GH/Q3.flac', title => 'Q3', artist => 'Queen', album => 'Greatest Hits', disc => 1, tracknum => 3, rating => 80),
    ];
    my $ghBruce = [
        MockTrack->new(id => 9614, url => 'file:///music/GH/B1.flac', title => 'B1', artist => 'Bruce Springsteen', album => 'Greatest Hits', disc => 1, tracknum => 1, rating => 80),
        MockTrack->new(id => 9615, url => 'file:///music/GH/B2.flac', title => 'B2', artist => 'Bruce Springsteen', album => 'Greatest Hits', disc => 1, tracknum => 2, rating => 80),
        MockTrack->new(id => 9616, url => 'file:///music/GH/B3.flac', title => 'B3', artist => 'Bruce Springsteen', album => 'Greatest Hits', disc => 1, tracknum => 3, rating => 80),
    ];
    my $vaOther = [
        MockTrack->new(id => 9617, url => 'file:///music/VA/1.flac', title => 'V1', artist => 'FreshOpener', album => 'Summer Sampler', disc => 1, tracknum => 1, rating => 80),
        MockTrack->new(id => 9618, url => 'file:///music/VA/2.flac', title => 'V2', artist => 'Queen', album => 'Summer Sampler', disc => 1, tracknum => 2, rating => 80),
        MockTrack->new(id => 9619, url => 'file:///music/VA/3.flac', title => 'V3', artist => 'AnotherBand', album => 'Summer Sampler', disc => 1, tracknum => 3, rating => 80),
    ];
    my ($cdA, $cdAlb) = Plugins::OmniFlow::Albums::_buildAlbumCooldownSets([$ghQueen->[0]], [], { artistCooldown => 1, albumCooldown => 1 }, undef);
    ok($cdAlb->{'queen|greatest hits'}, 'v1.6.3 _buildAlbumCooldownSets keys album cooldown by artist|album');
    my %ghMeta = map { $_->url => { rating => 80 } } (@$ghQueen, @$ghBruce, @$vaOther);
    my $resBruceGh = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('ghb', $ghBruce, \%ghMeta, { albumMinTracks => 3, unratedMode => 'exclude', minRating => 60 }, { cooldownAlbums => $cdAlb });
    is($resBruceGh->{ok}, 1, 'v1.6.3 albumCooldown on Queen Greatest Hits does not block Bruce Springsteen Greatest Hits');
    my $resVaCd = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('va', $vaOther, \%ghMeta, { albumMinTracks => 3, unratedMode => 'exclude', minRating => 60 }, { cooldownArtists => $cdA });
    is($resVaCd->{reason}, 'artist_cooldown', 'v1.6.3 artistCooldown inspects non-first tracks on multi-artist albums');

    # 3. unratedMode=ratio respects allowUnratedAlbum slot flag
    my $unrAlb = [
        MockTrack->new(id => 9621, url => 'file:///music/Unr/1.flac', title => 'U1', artist => 'NoRateBand', album => 'NoRateLP', disc => 1, tracknum => 1),
        MockTrack->new(id => 9622, url => 'file:///music/Unr/2.flac', title => 'U2', artist => 'NoRateBand', album => 'NoRateLP', disc => 1, tracknum => 2),
        MockTrack->new(id => 9623, url => 'file:///music/Unr/3.flac', title => 'U3', artist => 'NoRateBand', album => 'NoRateLP', disc => 1, tracknum => 3),
    ];
    my $resRatioBlock = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('unr', $unrAlb, {}, { albumMinTracks => 3, unratedMode => 'ratio', minRating => 60 }, { allowUnratedAlbum => 0 });
    is($resRatioBlock->{reason}, 'unrated_album', 'v1.6.3 _evaluateAlbumEligibility rejects unrated album under unratedMode=ratio when slot is disallowed');
    my $resRatioAllow = Plugins::OmniFlow::Albums::_evaluateAlbumEligibility('unr', $unrAlb, {}, { albumMinTracks => 3, unratedMode => 'ratio', minRating => 60 }, { allowUnratedAlbum => 1 });
    is($resRatioAllow->{ok}, 1, 'v1.6.3 _evaluateAlbumEligibility allows unrated album under unratedMode=ratio on unrated slot');

    # 4. Retry cap <= 8 for 20-seed albums, spread sampling in _pickSeedForAttempt, and single-seed respects maxRetries
    my @twentySeeds = map {
        MockTrack->new(id => 9700 + $_, url => "file:///music/BigAlb/$_.flac", title => "B$_", artist => 'BigBand', album => 'BigLP', disc => 1, tracknum => $_, secs => 220)
    } (1 .. 20);
    my ($am20, $asm20, undef, $eff20, $maxR20) = Plugins::OmniFlow::Albums::_prepareAlbumContext(
        \@twentySeeds, { playbackMode => 'albums', mixSource => 'musicip', albumMaxSeedTracks => 20, fallbackBehavior => 'retry_next_seed' }
    );
    is($am20, 1, 'v1.6.3 _prepareAlbumContext enables albumMode for 20-seed album');
    is($asm20, 'album', 'v1.6.3 _prepareAlbumContext detects multi-seed album');
    is($maxR20, 8, 'v1.6.3 _prepareAlbumContext caps multi-seed maxRetries at 8');
    my $spreadLast = Plugins::OmniFlow::Plugin::_pickSeedForAttempt({
        albumMode => 1, albumSeedMode => 'album', profile => { fallbackBehavior => 'retry_next_seed' },
        seeds => $eff20, attempt => 7, maxRetries => $maxR20,
    });
    is($spreadLast->title, 'B20', 'v1.6.3 _pickSeedForAttempt reaches final album track even with retry cap=8 over 20 seeds');
    my (undef, $asm1, undef, undef, $maxR1) = Plugins::OmniFlow::Albums::_prepareAlbumContext(
        [$twentySeeds[0]], { playbackMode => 'albums', mixSource => 'musicip', maxRetries => 3, fallbackBehavior => 'retry_next_seed' }
    );
    is($asm1, 'single', 'v1.6.3 _prepareAlbumContext detects single-seed albumMode');
    is($maxR1, 3, 'v1.6.3 single-seed albumMode honors profile maxRetries up to 3');

    # 5. Batched LibraryView + meta lookup and fallback similar-artist rank + multi-album fill
    my @metaBatchSizes;
    my $lvBatchCalls = 0;
    my $lvSingleCalls = 0;
    my $fbSeed = MockTrack->new(id => 9800, url => 'file:///music/Fb/Seed/1.flac', title => 'FS', artist => 'OriginBand', album => 'OriginLP', genre => 'Indie', secs => 200);
    my @fbSimTop = map { MockTrack->new(id => 9810 + $_, url => "file:///music/Fb/Top/$_.flac", title => "T$_", artist => 'Zebra Twin', album => 'Best Match LP', genre => 'Indie', secs => 210, rating => 85) } (1 .. 3);
    my @fbSimLow = map { MockTrack->new(id => 9820 + $_, url => "file:///music/Fb/Low/$_.flac", title => "L$_", artist => 'Alpha Distant', album => 'Alpha Distant LP', genre => 'Indie', secs => 210, rating => 85) } (1 .. 3);
    local *Slim::Schema::dbh = sub { return undef };
    local *Slim::Schema::search = sub {
        my @all = ($fbSeed, @fbSimLow, @fbSimTop);
        my $idx = 0;
        return bless { next_cb => sub { return $idx < @all ? $all[$idx++] : undef } }, 'MockResultSetFn';
    };
    {
        package MockResultSetFn;
        sub next { my $self = shift; return $self->{next_cb}->(); }
    }
    local *Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists = sub { return ['Zebra Twin', 'Alpha Distant']; };
    local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub {
        my ($urls) = @_;
        push @metaBatchSizes, scalar(@{$urls || []});
        return { map { $_ => { rating => 85 } } @{$urls || []} };
    };
    local *Plugins::OmniFlow::Plugin::_batchFetchLibraryViewTrackIds = sub {
        $lvBatchCalls++;
        my ($lib, $ids) = @_;
        return { map { $_ => 1 } @{$ids || []} };
    };
    local *Plugins::OmniFlow::Plugin::_isTrackInLibraryView = sub { $lvSingleCalls++; return 1; };
    my $fbUrls;
    my $fbState = {
        client     => MockClient->new('fb_rank_cli', 'FbPlayer'),
        cb         => sub { $fbUrls = $_[1]; },
        profile    => { playbackMode => 'albums', albumsToAdd => 2, albumMinTracks => 3, albumMaxTracks => 25, albumFallbackMode => 'auto_then_genre', minRating => 60, unratedMode => 'exclude', popularityMode => 'off', tasteSource => 'off' },
        libraryId  => 'lib_indie',
        seeds      => [$fbSeed],
        seedAlbumKey => Plugins::OmniFlow::Albums::_albumIdentity($fbSeed),
        albumMode  => 1,
        albumVotes => {},
        skipStats  => {},
        selected   => [],
    };
    local *Slim::Player::Playlist::playList = sub { return []; };
    Plugins::OmniFlow::Albums::_finalizeAlbumSelection($fbState);
    is($lvBatchCalls, 1, 'v1.6.3 _finalizeAlbumSelection batches LibraryView checks instead of querying per track');
    is($lvSingleCalls, 0, 'v1.6.3 _evaluateAlbumEligibility avoids per-track _isTrackInLibraryView when libraryViewSet is provided');
    is($metaBatchSizes[0], 6, 'v1.6.3 _finalizeAlbumSelection batches persistent metadata for fallback chunk (all 6 tracks in 1 query)');
    is(scalar(@{$fbUrls || []}), 6, 'v1.6.3 fallback honors albumsToAdd=2 and returns both eligible distinct-artist albums');
    ok(scalar(($fbUrls->[0] || '') =~ m{/Fb/Top/1\.flac$}), 'v1.6.3 fallback ranks #1 similar artist (Zebra Twin) ahead of #2 alphabetical (Alpha Distant)');

    # 5b. DB-path test for _collectLocalFallbackAlbums + _loadFallbackAlbumChunk
    {
        package MockFbDbh;
        sub new { my ($cls, $fn) = @_; return bless { fn => $fn }, $cls; }
        sub selectall_arrayref { my ($self, $sql, $attr, @binds) = @_; return $self->{fn}->($sql, @binds); }
    }
    {
        package MockFbRs;
        sub search {
            my ($self, $cond) = @_;
            my @urls = @{$cond->{url}{'-in'} || []};
            my @found = grep { defined $_ } map { $main::TRACKS_BY_URL{$_} } @urls;
            return bless { items => \@found }, 'MockFbRsRes';
        }
        package MockFbRsRes;
        sub all { my $self = shift; return @{$self->{items} || []}; }
    }
    my $dbSqlCount = 0;
    local %main::TRACKS_BY_URL = (%main::TRACKS_BY_URL, map { $_->url => $_ } (@fbSimLow, @fbSimTop));
    local *Slim::Schema::rs = sub { return bless {}, 'MockFbRs'; };
    my $mockFbDbh = MockFbDbh->new(sub {
        my ($sql, @binds) = @_;
        $dbSqlCount++;
        return [[201], [202]] if $sql =~ /JOIN contributors/i;
        return [[1, 'Indie']] if $sql =~ /FROM genres/i;
        return [] if $sql =~ /JOIN genre_track/i;
        return [[201, 3], [202, 3]] if $sql =~ /COUNT\(\*\)/i;
        if ($sql =~ /FROM tracks t WHERE t\.album IN/i) {
            return [
                (map { [201, $_->url] } @fbSimLow),
                (map { [202, $_->url] } @fbSimTop),
            ];
        }
        return [];
    });
    local *Slim::Schema::dbh = sub { return $mockFbDbh };
    my $dbFbUrls;
    my $dbFbState = {
        client     => MockClient->new('fb_db_cli', 'FbDbPlayer'),
        cb         => sub { $dbFbUrls = $_[1]; },
        profile    => { playbackMode => 'albums', albumsToAdd => 1, albumMinTracks => 3, albumMaxTracks => 25, albumFallbackMode => 'auto_then_genre', minRating => 60, unratedMode => 'exclude', popularityMode => 'off', tasteSource => 'off' },
        libraryId  => 'lib_indie',
        seeds      => [$fbSeed],
        seedAlbumKey => Plugins::OmniFlow::Albums::_albumIdentity($fbSeed),
        albumMode  => 1,
        albumVotes => {},
        skipStats  => {},
        selected   => [],
    };
    Plugins::OmniFlow::Albums::_finalizeAlbumSelection($dbFbState);
    ok($dbSqlCount >= 3, 'v1.6.3 _collectLocalFallbackAlbums exercises SQLite DB query and _loadFallbackAlbumChunk path');
    is(scalar(@{$dbFbUrls || []}), 3, 'v1.6.3 SQLite DB fallback path loads and selects full winning album');
    ok(scalar(($dbFbUrls->[0] || '') =~ m{/Fb/Top/1\.flac$}), 'v1.6.3 SQLite DB fallback path preserves similar-artist ranking over SQL album ID order');

    # 6. Test Profile (startProfileTestRun) honors playbackMode=albums across single-seed R1 -> multi-seed R2
    my @tpA = map { MockTrack->new(id => 9900 + $_, url => "file:///music/TP/A/$_.flac", title => "TPA$_", artist => 'TpArtistA', album => 'TpAlbA', disc => 1, tracknum => $_, genre => 'Rock', secs => 210, rating => 85, albumTracks => undef) } (1 .. 3);
    my @tpB = map { MockTrack->new(id => 9910 + $_, url => "file:///music/TP/B/$_.flac", title => "TPB$_", artist => 'TpArtistB', album => 'TpAlbB', disc => 1, tracknum => $_, genre => 'Rock', secs => 210, rating => 85, albumTracks => undef) } (1 .. 3);
    my $tpSeed = MockTrack->new(id => 9920, url => 'file:///music/TP/Seed/1.flac', title => 'TPSeed', artist => 'TpSeedArt', album => 'TpSeedLP', disc => 1, tracknum => 1, genre => 'Rock', secs => 210, rating => 85);
    $_->{albumTracks} = \@tpA for @tpA;
    $_->{albumTracks} = \@tpB for @tpB;
    local %main::TRACKS_BY_URL = (%main::TRACKS_BY_URL, map { $_->url => $_ } ($tpSeed, @tpA, @tpB));
    local *Plugins::OmniFlow::Plugin::_findSeedTrackByQuery = sub { return $tpSeed; };
    local *Plugins::OmniFlow::Plugin::_getFrequentSeedTracks = sub { return [$tpSeed]; };
    local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub {
        my ($tr) = @_;
        return ($tr && $tr->albumname eq 'TpAlbA') ? \@tpA : (($tr && $tr->albumname eq 'TpAlbB') ? \@tpB : []);
    };
    my @tpSeenSeedModes;
    local *Plugins::OmniFlow::MixSource::MusicIP::_fetchMusicIpMix = sub {
        my ($st) = @_;
        push @tpSeenSeedModes, $st->{albumSeedMode} . ':' . scalar(@{$st->{seeds} || []});
        my @cands = ($st->{rounds_hint} || 0) == 0 && !$st->{albumVotes}{'id:0'} && !@{$st->{seeds} || []} ? () : ();
        my $pickSet = (scalar(@{$st->{seeds} || []}) >= 3) ? \@tpB : \@tpA;
        my $resBody = join("\n", map { my $p = $_->url; $p =~ s{^file://}{}; $p } @$pickSet);
        $st->{attempt} = $st->{maxRetries};
        Plugins::OmniFlow::MixSource::MusicIP::_handleMusicIpResponse($st, $st->{seeds}[0], $resBody);
    };
    my $tpAlbJobId = Plugins::OmniFlow::Plugin::startProfileTestRun({
        profile => {
            id => 'tp_alb', name => 'Test Alb', mixSource => 'musicip', playbackMode => 'albums',
            albumMinTracks => 3, albumMaxTracks => 25, minRating => 60, unratedMode => 'exclude', albumFallbackMode => 'off',
            popularityMode => 'off', tasteSource => 'off', journeyMode => 'off',
        },
        artist => 'TpSeedArt',
        title  => 'TPSeed',
        targetCount => 6,
        maxRounds => 3,
    });
    my $tpAlbStatus = Plugins::OmniFlow::Plugin::getProfileTestStatus($tpAlbJobId);
    is($tpAlbStatus->{status}, 'done', 'v1.6.3 Test Profile completes Album Mode job');
    is($tpAlbStatus->{albumMode}, 1, 'v1.6.3 getProfileTestStatus exposes albumMode=1');
    is($tpAlbStatus->{foundCount}, 6, 'v1.6.3 Test Profile queues full albums from both rounds (6 tracks)');
    is(join('>', @tpSeenSeedModes), 'single:1>album:3', 'v1.6.3 Test Profile runs R1 single-seed and R2 multi-seed using R1 winning album');

    # 7. _finalizeAlbumSelection ignores track-level unratedSlots on disallowed album round index
    my @unrOnly = map { MockTrack->new(id => 9950 + $_, url => "file:///music/UnrR/$_.flac", title => "UR$_", artist => 'UnrArt', album => 'UnrLP', disc => 1, tracknum => $_, genre => 'Rock', secs => 200) } (1 .. 3);
    local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub {
        my ($tr) = @_;
        return ($tr && $tr->albumname eq 'UnrLP') ? \@unrOnly : [];
    };
    local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub { return {}; };
    local *Slim::Player::Playlist::playList = sub { return []; };
    my $unrDenyUrls;
    my $unrDenyState = {
        client          => MockClient->new('unr_deny_cli', 'UnrDeny'),
        cb              => sub { $unrDenyUrls = $_[1]; },
        profile         => { playbackMode => 'albums', albumsToAdd => 1, albumMinTracks => 3, albumMaxTracks => 25, albumFallbackMode => 'off', fallbackBehavior => 'stop_strict', minRating => 60, unratedMode => 'ratio', unratedRatioCount => 1, unratedRatioInterval => 4, popularityMode => 'off', tasteSource => 'off' },
        seeds           => [$fbSeed],
        seedAlbumKey    => Plugins::OmniFlow::Albums::_albumIdentity($fbSeed),
        albumMode       => 1,
        albumRoundIndex => 0,
        unratedSlots    => 2,
        albumVotes      => { 'id:9950' => { albumKey => 'id:9950', title => 'UnrLP', artist => 'UnrArt', repTrack => $unrOnly[0], votes => 3, scoreSum => 270, maxScore => 92, seedHits => { 0 => 1 }, voteByUrl => {} } },
        skipStats       => {},
        selected        => [],
    };
    Plugins::OmniFlow::Albums::_finalizeAlbumSelection($unrDenyState);
    is(scalar(@{$unrDenyUrls || []}), 0, 'v1.6.3 unratedMode=ratio ignores unratedSlots on disallowed albumRoundIndex under stop_strict');

    # 7b. Album Mode non-strict unratedMode=ratio falls back to unrated album when round would otherwise be empty (never picks low-rated album)
    my @lowOnly = map { MockTrack->new(id => 9955 + $_, url => "file:///music/LowR/$_.flac", title => "LR$_", artist => 'LowArt', album => 'LowLP', disc => 1, tracknum => $_, genre => 'Rock', secs => 200, rating => 40) } (1 .. 3);
    local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub {
        my ($tr) = @_;
        return ($tr && $tr->albumname eq 'UnrLP') ? \@unrOnly : (($tr && $tr->albumname eq 'LowLP') ? \@lowOnly : []);
    };
    local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub {
        my ($urls) = @_;
        return { map { $_ => ($_ =~ /LowR/ ? { rating => 40 } : {}) } @{$urls || []} };
    };
    my $unrFbUrls;
    my $unrFbState = {
        client          => MockClient->new('unr_fb_cli', 'UnrFb'),
        cb              => sub { $unrFbUrls = $_[1]; },
        profile         => { playbackMode => 'albums', albumsToAdd => 1, albumMinTracks => 3, albumMaxTracks => 25, albumFallbackMode => 'off', fallbackBehavior => 'retry_next_seed', minRating => 60, unratedMode => 'ratio', unratedRatioCount => 1, unratedRatioInterval => 10, popularityMode => 'off', tasteSource => 'off' },
        seeds           => [$fbSeed],
        seedAlbumKey    => Plugins::OmniFlow::Albums::_albumIdentity($fbSeed),
        albumMode       => 1,
        albumRoundIndex => 0,
        albumVotes      => {
            'id:9950' => { albumKey => 'id:9950', title => 'UnrLP', artist => 'UnrArt', repTrack => $unrOnly[0], votes => 3, scoreSum => 270, maxScore => 92, seedHits => { 0 => 1 }, voteByUrl => {} },
            'id:9955' => { albumKey => 'id:9955', title => 'LowLP', artist => 'LowArt', repTrack => $lowOnly[0], votes => 3, scoreSum => 290, maxScore => 98, seedHits => { 0 => 1 }, voteByUrl => {} },
        },
        skipStats       => {},
        selected        => [],
    };
    Plugins::OmniFlow::Albums::_finalizeAlbumSelection($unrFbState);
    my @unrFbAlbs = map { $_->{title} } @{$unrFbState->{selectedAlbumBlocks} || []};
    is(scalar(@unrFbAlbs), 1, 'v1.8.0 Album Mode unratedMode=ratio falls back to unrated album when round would be empty');
    is($unrFbAlbs[0], 'UnrLP', 'v1.8.0 Album Mode ratio fallback selects unrated album and never low-rated album');
    local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub {
        my ($tr) = @_;
        return ($tr && $tr->albumname eq 'UnrLP') ? \@unrOnly : [];
    };
    local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub { return {}; };

    # 8. Multi-album unratedMode=ratio caps unrated albums per batch (max 1 for 1-in-4 with albumsToAdd=3)
    my @mUnr1 = map { MockTrack->new(id => 9960 + $_, url => "file:///music/MUnr1/$_.flac", title => "MU1_$_", artist => 'UnrOne', album => 'UnrOneLP', disc => 1, tracknum => $_, genre => 'Rock', secs => 200) } (1 .. 2);
    my @mUnr2 = map { MockTrack->new(id => 9970 + $_, url => "file:///music/MUnr2/$_.flac", title => "MU2_$_", artist => 'UnrTwo', album => 'UnrTwoLP', disc => 1, tracknum => $_, genre => 'Rock', secs => 200) } (1 .. 2);
    my @mRat1 = map { MockTrack->new(id => 9980 + $_, url => "file:///music/MRat1/$_.flac", title => "MR1_$_", artist => 'RatOne', album => 'RatOneLP', disc => 1, tracknum => $_, genre => 'Rock', secs => 200, rating => 85) } (1 .. 2);
    my %capMap = (
        $mUnr1[0]->url => \@mUnr1,
        $mUnr2[0]->url => \@mUnr2,
        $mRat1[0]->url => \@mRat1,
    );
    local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub { my ($tr) = @_; return $capMap{$tr->url} || []; };
    local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub {
        my ($urls) = @_;
        return { map { $_ => ($_ =~ /MRat1/ ? { rating => 85 } : {}) } @{$urls || []} };
    };
    my $capUrls;
    my $capState = {
        client          => MockClient->new('unr_cap_cli', 'UnrCap'),
        cb              => sub { $capUrls = $_[1]; },
        profile         => { playbackMode => 'albums', albumsToAdd => 3, albumMinTracks => 2, albumMaxTracks => 25, albumFallbackMode => 'off', minRating => 60, unratedMode => 'ratio', unratedRatioCount => 1, unratedRatioInterval => 4, popularityMode => 'off', tasteSource => 'off' },
        seeds           => [$fbSeed],
        seedAlbumKey    => Plugins::OmniFlow::Albums::_albumIdentity($fbSeed),
        albumMode       => 1,
        albumRoundIndex => 3,
        albumVotes      => {
            'id:9960' => { albumKey => 'id:9960', title => 'UnrOneLP', artist => 'UnrOne', repTrack => $mUnr1[0], votes => 3, scoreSum => 290, maxScore => 98, seedHits => { 0 => 1 }, voteByUrl => {} },
            'id:9970' => { albumKey => 'id:9970', title => 'UnrTwoLP', artist => 'UnrTwo', repTrack => $mUnr2[0], votes => 3, scoreSum => 280, maxScore => 95, seedHits => { 0 => 1 }, voteByUrl => {} },
            'id:9980' => { albumKey => 'id:9980', title => 'RatOneLP', artist => 'RatOne', repTrack => $mRat1[0], votes => 3, scoreSum => 240, maxScore => 82, seedHits => { 0 => 1 }, voteByUrl => {} },
        },
        skipStats       => {},
        selected        => [],
    };
    Plugins::OmniFlow::Albums::_finalizeAlbumSelection($capState);
    my @capAlbs = map { $_->{title} } @{$capState->{selectedAlbumBlocks} || []};
    is(scalar(@capAlbs), 2, 'v1.6.3 multi-album unratedMode=ratio caps unrated picks to 1 and includes rated album (drops 2nd unrated)');
    is($capAlbs[0], 'UnrOneLP', 'v1.6.3 multi-album unratedMode=ratio keeps highest-scored unrated album in the single unrated slot');
    is($capAlbs[1], 'RatOneLP', 'v1.6.3 multi-album unratedMode=ratio fills remaining slot with rated album');

    # 9. Short mixer batch tops up remaining albumsToAdd slot(s) via local fallback without displacing mixer winner
    local *Slim::Schema::dbh = sub { return undef };
    local *Slim::Schema::search = sub {
        my @all = ($fbSeed, @fbSimTop);
        my $idx = 0;
        return bless { next_cb => sub { return $idx < @all ? $all[$idx++] : undef } }, 'MockResultSetFn';
    };
    local *Plugins::OmniFlow::ExternalData::_getCachedSimilarArtists = sub { return ['Zebra Twin']; };
    local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub { my ($tr) = @_; return ($tr && $tr->albumname eq 'RatOneLP') ? \@mRat1 : []; };
    local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub {
        my ($urls) = @_;
        return { map { $_ => { rating => 85 } } @{$urls || []} };
    };
    my $topUpUrls;
    my $topUpState = {
        client       => MockClient->new('fb_topup_cli', 'FbTopUp'),
        cb           => sub { $topUpUrls = $_[1]; },
        profile      => { playbackMode => 'albums', albumsToAdd => 2, albumMinTracks => 2, albumMaxTracks => 25, albumFallbackMode => 'auto_then_genre', minRating => 60, unratedMode => 'exclude', popularityMode => 'off', tasteSource => 'off' },
        seeds        => [$fbSeed],
        seedAlbumKey => Plugins::OmniFlow::Albums::_albumIdentity($fbSeed),
        albumMode    => 1,
        albumVotes   => { 'id:9980' => { albumKey => 'id:9980', title => 'RatOneLP', artist => 'RatOne', repTrack => $mRat1[0], votes => 3, scoreSum => 270, maxScore => 92, seedHits => { 0 => 1 }, voteByUrl => {} } },
        skipStats    => {},
        selected     => [],
    };
    Plugins::OmniFlow::Albums::_finalizeAlbumSelection($topUpState);
    my @topUpAlbs = map { $_->{title} } @{$topUpState->{selectedAlbumBlocks} || []};
    is(join(',', @topUpAlbs), 'RatOneLP,Best Match LP', 'v1.6.3 short mixer batch keeps mixer winner #1 and tops up slot #2 from local fallback');
    ok(scalar(($topUpState->{selectedAlbumBlocks}[0]{scoreInfo}{route} || '') =~ /mix_engine$/), 'v1.6.3 fallback top-up preserves mix_engine winner route');
    ok(scalar(($topUpState->{selectedAlbumBlocks}[1]{scoreInfo}{route} || '') =~ /similar_artist$/), 'v1.6.4 fallback top-up reports similar_artist route per entry');
}

# v1.6.4: Album Mode soft biases (metadata + rating quota), unique seed URL counting, and accurate consensus denominator
{
    no warnings 'redefine';
    my $nowB = 1_800_000_000;

    # 1. _collectAlbumVotes deduplicates repeated retries of the same single seed URL
    my $sOne = MockTrack->new(id => 10100, url => 'file:///music/Seed/only.flac', title => 'OnlySeed', artist => 'SeedArt', album => 'SeedLP');
    my $cAlb = MockTrack->new(id => 10101, url => 'file:///music/Cand/1.flac', title => 'C1', artist => 'CandArt', album => 'CandLP');
    my $vState = { albumSeedMode => 'single', seedAlbumKey => 'id:10100', albumVotes => {}, attempt => 0, maxRetries => 3 };
    for my $att (0 .. 2) {
        $vState->{attempt} = $att;
        Plugins::OmniFlow::Albums::_collectAlbumVotes($vState, [{ track => $cAlb }], $sOne);
    }
    my ($vCand) = values %{$vState->{albumVotes}};
    is(scalar(keys %{$vCand->{seedHits} || {}}), 1, 'v1.6.4 _collectAlbumVotes counts 3 retries of the same seed URL as 1 unique seed hit');
    is(scalar(keys %{$vState->{albumTriedSeedKeys} || {}}), 1, 'v1.6.4 albumTriedSeedKeys records 1 unique seed');

    # 2. _computeAlbumBiasMeta aggregates max(lastPlayed), avg(playCount), median(added)
    my @bmTracks = (
        MockTrack->new(id => 10111, url => 'file:///music/BM/1.flac', title => 'BM1', artist => 'BmArt', album => 'BmLP'),
        MockTrack->new(id => 10112, url => 'file:///music/BM/2.flac', title => 'BM2', artist => 'BmArt', album => 'BmLP'),
        MockTrack->new(id => 10113, url => 'file:///music/BM/3.flac', title => 'BM3', artist => 'BmArt', album => 'BmLP'),
    );
    my $bmMeta = {
        $bmTracks[0]->url => { lastPlayed => $nowB - 10 * 86400, playCount => 2, added => $nowB - 1000 * 86400 },
        $bmTracks[1]->url => { lastPlayed => $nowB - 2 * 86400,  playCount => 4, added => $nowB - 990 * 86400 },
        $bmTracks[2]->url => { lastPlayed => $nowB - 300 * 86400, playCount => 6, added => $nowB - 1 * 86400 }, # single re-tagged outlier
    };
    my $agg = Plugins::OmniFlow::Albums::_computeAlbumBiasMeta(\@bmTracks, $bmMeta);
    is($agg->{lastPlayed}, $nowB - 2 * 86400, 'v1.6.4 _computeAlbumBiasMeta uses max lastPlayed across album');
    is($agg->{playCount}, 4, 'v1.6.4 _computeAlbumBiasMeta uses avg playCount across album');
    is($agg->{added}, $nowB - 990 * 86400, 'v1.6.4 _computeAlbumBiasMeta uses median added (ignores single replaced file)');

    # 3. _finalizeAlbumSelection blends lastPlayed/playCount/added bias into album ranking
    my @oldUnplayed = map { MockTrack->new(id => 10120 + $_, url => "file:///music/OldLP/$_.flac", title => "O$_", artist => 'OldArt', album => 'OldDustyLP', disc => 1, tracknum => $_, genre => 'Rock', secs => 200, rating => 75) } (1 .. 2);
    my @freshPlayed = map { MockTrack->new(id => 10130 + $_, url => "file:///music/NewLP/$_.flac", title => "N$_", artist => 'NewArt', album => 'JustPlayedLP', disc => 1, tracknum => $_, genre => 'Rock', secs => 200, rating => 75) } (1 .. 2);
    my %bAlbMap = (
        $oldUnplayed[0]->url => \@oldUnplayed,
        $freshPlayed[0]->url => \@freshPlayed,
    );
    local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub { my ($tr) = @_; return $bAlbMap{$tr->url} || []; };
    local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub {
        my ($urls) = @_;
        my %m;
        for my $u (@{$urls || []}) {
            if ($u =~ /OldLP/) {
                $m{$u} = { rating => 75, lastPlayed => $nowB - 365 * 86400, playCount => 1, added => $nowB - 800 * 86400 };
            }
            else {
                $m{$u} = { rating => 75, lastPlayed => $nowB - 86400, playCount => 40, added => $nowB - 5 * 86400 };
            }
        }
        return \%m;
    };
    local *Slim::Player::Playlist::playList = sub { return []; };
    my $biasState = {
        client       => MockClient->new('alb_bias_cli', 'AlbBias'),
        cb           => sub {},
        profile      => {
            playbackMode => 'albums', albumsToAdd => 1, albumMinTracks => 2, albumMaxTracks => 25,
            albumFallbackMode => 'off', minRating => 60, unratedMode => 'exclude',
            popularityMode => 'off', tasteSource => 'off',
            lastPlayedBiasMode => 'least_recent', lastPlayedBiasStrength => 100,
            playCountBiasMode  => 'lower', playCountBiasStrength => 100,
        },
        seeds        => [$sOne],
        seedAlbumKey => 'id:10100',
        albumMode    => 1,
        albumVotes   => {
            'id:10120' => { albumKey => 'id:10120', title => 'OldDustyLP',   artist => 'OldArt', repTrack => $oldUnplayed[0], votes => 2, scoreSum => 140, maxScore => 70, seedHits => { 0 => 1 }, voteByUrl => {} },
            'id:10130' => { albumKey => 'id:10130', title => 'JustPlayedLP', artist => 'NewArt', repTrack => $freshPlayed[0], votes => 2, scoreSum => 160, maxScore => 80, seedHits => { 0 => 1 }, voteByUrl => {} },
        },
        skipStats    => {},
        selected     => [],
    };
    Plugins::OmniFlow::Albums::_finalizeAlbumSelection($biasState);
    is($biasState->{selectedAlbumBlocks}[0]{title}, 'OldDustyLP', 'v1.6.4 Album Mode least_recent+lower bias lifts neglected album ahead of slightly higher acoustic score');

    # 4. Album Mode rating quota prioritizes >= target when share < pct and updates counters per picked album
    my $qCounters = { ratedTotal => 2, ratedHigh => 0 };
    my @qHi = map { MockTrack->new(id => 10140 + $_, url => "file:///music/HiLP/$_.flac", title => "H$_", artist => 'HiArt', album => 'HiStarLP', disc => 1, tracknum => $_, genre => 'Rock', secs => 200, rating => 90) } (1 .. 2);
    my @qLo = map { MockTrack->new(id => 10150 + $_, url => "file:///music/LoLP/$_.flac", title => "L$_", artist => 'LoArt', album => 'MidStarLP', disc => 1, tracknum => $_, genre => 'Rock', secs => 200, rating => 65) } (1 .. 2);
    my %qAlbMap = (
        $qHi[0]->url => \@qHi,
        $qLo[0]->url => \@qLo,
    );
    local *Plugins::OmniFlow::Albums::_getAlbumTracks = sub { my ($tr) = @_; return $qAlbMap{$tr->url} || []; };
    local *Plugins::OmniFlow::Filters::_batchFetchPersistentMeta = sub {
        my ($urls) = @_;
        return { map { $_ => ($_ =~ /HiLP/ ? { rating => 90 } : { rating => 65 }) } @{$urls || []} };
    };
    my $qState = {
        client             => MockClient->new('alb_q_cli', 'AlbQ'),
        cb                 => sub {},
        ratingBiasCounters => $qCounters,
        profile            => {
            playbackMode => 'albums', albumsToAdd => 1, albumMinTracks => 2, albumMaxTracks => 25,
            albumFallbackMode => 'off', minRating => 60, unratedMode => 'exclude',
            popularityMode => 'off', tasteSource => 'off',
            ratingBiasPct => 50, ratingBiasTarget => 80,
        },
        seeds              => [$sOne],
        seedAlbumKey       => 'id:10100',
        albumMode          => 1,
        albumVotes         => {
            'id:10140' => { albumKey => 'id:10140', title => 'HiStarLP',  artist => 'HiArt', repTrack => $qHi[0], votes => 2, scoreSum => 140, maxScore => 70, seedHits => { 0 => 1 }, voteByUrl => {} },
            'id:10150' => { albumKey => 'id:10150', title => 'MidStarLP', artist => 'LoArt', repTrack => $qLo[0], votes => 2, scoreSum => 180, maxScore => 90, seedHits => { 0 => 1 }, voteByUrl => {} },
        },
        skipStats          => {},
        selected           => [],
    };
    Plugins::OmniFlow::Albums::_finalizeAlbumSelection($qState);
    is($qState->{selectedAlbumBlocks}[0]{title}, 'HiStarLP', 'v1.6.4 Album Mode ratingBiasPct prioritizes high-rated album when below quota');
    is($qCounters->{ratedTotal}, 3, 'v1.6.4 Album Mode increments ratedTotal per selected album');
    is($qCounters->{ratedHigh}, 1, 'v1.6.4 Album Mode increments ratedHigh when selected album avgRating >= target');

    # 5. Once rating quota is met, _reorderAlbumsByRatingBias keeps highest-ranked candidate (matches Track Mode)
    my @favPool = (
        { title => 'Fav1', res => { avgRating => 90 } },
        { title => 'Fav2', res => { avgRating => 88 } },
        { title => 'Fav3', res => { avgRating => 85 } },
        { title => 'Low1', res => { avgRating => 60 } },
    );
    my @fav30 = @favPool;
    Plugins::OmniFlow::Albums::_reorderAlbumsByRatingBias(\@fav30, 80, { ratedTotal => 10, ratedHigh => 10 }, 30);
    is(join(',', map { $_->{title} } @fav30), 'Fav1,Fav2,Fav3,Low1', 'v1.6.4 ratingBiasPct=30 does not suppress top-ranked favorites once quota is met');
    my @fav10 = @favPool;
    Plugins::OmniFlow::Albums::_reorderAlbumsByRatingBias(\@fav10, 80, { ratedTotal => 10, ratedHigh => 10 }, 10);
    is(join(',', map { $_->{title} } @fav10), 'Fav1,Fav2,Fav3,Low1', 'v1.6.4 ratingBiasPct=10 does not suppress top-ranked favorites once quota is met');
    my @mixMet = (
        { title => 'LowTop', res => { avgRating => 60 } },
        { title => 'Fav2nd', res => { avgRating => 90 } },
    );
    Plugins::OmniFlow::Albums::_reorderAlbumsByRatingBias(\@mixMet, 80, { ratedTotal => 10, ratedHigh => 5 }, 30);
    is(join(',', map { $_->{title} } @mixMet), 'LowTop,Fav2nd', 'v1.6.4 rating quota met preserves higher-ranked lower-rated album without forcing swap');
}

# --- v1.8.0 EZ Mode: 7-level Popular <-> Adventurous presets, MusiCNN baseline, upgrade safety, and Live DSTM endpoint ---
{
    ok(defined &Plugins::OmniFlow::EzMode::clampLevel, 'v1.8.0 EzMode::clampLevel exists');
    is(Plugins::OmniFlow::EzMode::clampLevel(undef), 4, 'v1.8.0 clampLevel(undef) defaults to 4');
    is(Plugins::OmniFlow::EzMode::clampLevel(''), 4, 'v1.8.0 clampLevel("") defaults to 4');
    is(Plugins::OmniFlow::EzMode::clampLevel(0), 1, 'v1.8.0 clampLevel(0) clamps to 1');
    is(Plugins::OmniFlow::EzMode::clampLevel(9), 7, 'v1.8.0 clampLevel(9) clamps to 7');

    my $presets = Plugins::OmniFlow::EzMode::getPresets();
    is(scalar(keys %$presets), 7, 'v1.8.0 EzMode exposes all 7 preset levels');
    for my $lvl (1 .. 7) {
        is($presets->{$lvl}{audiomuseEngine}, 'musicnn', "v1.8.0 EZ level $lvl keeps AudioMuse MusiCNN baseline");
        is($presets->{$lvl}{audiomuseVocalMode}, 'mixed', "v1.8.0 EZ level $lvl keeps mixed vocal mode");
    }
    is($presets->{1}{minRating}, 60, 'v1.8.0 EZ level 1 enforces 3* (60) minimum rating floor');
    is($presets->{1}{unratedMode}, 'ratio', 'v1.8.0 EZ level 1 uses ratio unrated mode so unrated libraries still play');
    is($presets->{1}{unratedRatioInterval}, 10, 'v1.8.0 EZ level 1 mixes 1/10 unrated tracks');
    is($presets->{1}{popularityMode}, 'only', 'v1.8.0 EZ level 1 uses hits only');
    is($presets->{1}{audiomuseMoodSimilarity}, 1, 'v1.8.0 EZ level 1 enables mood similarity');
    is($presets->{2}{minRating}, 60, 'v1.8.0 EZ level 2 enforces 3* (60) minimum rating floor');
    is($presets->{2}{unratedMode}, 'ratio', 'v1.8.0 EZ level 2 uses ratio unrated mode');
    is($presets->{4}{minRating}, 60, 'v1.8.0 EZ level 4 uses 3* rating floor');
    is($presets->{4}{unratedRatioInterval}, 5, 'v1.8.0 EZ level 4 mixes 1/5 unrated tracks');
    is($presets->{4}{journeyMode}, 'drift', 'v1.8.0 EZ level 4 uses gradual drift');
    is($presets->{7}{minRating}, 0, 'v1.8.0 EZ level 7 removes minimum rating floor');
    is($presets->{7}{unratedMode}, 'allow', 'v1.8.0 EZ level 7 allows all unrated tracks');
    is($presets->{7}{artistTrackFocus}, 'deep_cuts', 'v1.8.0 EZ level 7 focuses on deep cuts');
    is($presets->{7}{audiomuseMoodSimilarity}, 0, 'v1.8.0 EZ level 7 disables strict mood similarity');
    for my $lvl (1 .. 7) {
        ok($presets->{$lvl}{unratedMode} ne 'exclude', "v1.8.0 EZ level $lvl never excludes all unrated tracks");
    }

    # Existing/legacy profiles upgrading from <=1.7.0 never force EZ Mode on
    my $legacy = Plugins::OmniFlow::Plugin::_buildLegacyProfile();
    is($legacy->{ezMode}, 0, 'v1.8.0 legacy profile keeps ezMode disabled on upgrade');
    is($legacy->{ezLevel}, 4, 'v1.8.0 legacy profile defaults ezLevel to 4');

    # Sanitizing a profile with ezMode enabled reapplies the preset
    my $sanEz = Plugins::OmniFlow::Plugin::_sanitizeProfile({
        id        => 'ez_test',
        name      => 'EZ Test',
        ezMode    => 1,
        ezLevel   => 6,
        minRating => 80,
        mixSource => 'audiomuse',
    });
    is($sanEz->{ezMode}, 1, 'v1.8.0 sanitized EZ profile preserves ezMode=1');
    is($sanEz->{ezLevel}, 6, 'v1.8.0 sanitized EZ profile keeps level 6');
    is($sanEz->{minRating}, 40, 'v1.8.0 sanitized EZ profile overwrites minRating with level 6 preset');
    is($sanEz->{mixSource}, 'audiomuse', 'v1.8.0 sanitized EZ profile preserves user mixSource');
    is($sanEz->{audiomuseEngine}, 'musicnn', 'v1.8.0 sanitized EZ profile applies MusiCNN baseline');

    # Disabling EZ Mode keeps the EZ-populated values intact
    my $sanOff = Plugins::OmniFlow::Plugin::_sanitizeProfile({
        id        => 'ez_test',
        name      => 'EZ Test',
        ezMode    => 0,
        ezLevel   => 6,
        minRating => 40,
        artistTrackFocus => 'deep_cuts',
    });
    is($sanOff->{ezMode}, 0, 'v1.8.0 turning off EZ Mode stores ezMode=0');
    is($sanOff->{minRating}, 40, 'v1.8.0 turning off EZ Mode preserves populated minRating');
    is($sanOff->{artistTrackFocus}, 'deep_cuts', 'v1.8.0 turning off EZ Mode preserves populated focus');

    # Live DSTM endpoint: GET returns 405, POST updates player active profile + top-level default prefs
    my $ezClient = MockClient->new('aa:bb:cc:11:22:99', 'Office');
    local @main::CLIENTS = ($ezClient);
    local $main::PREFS{defaultProfileId} = 'default';
    local $main::PREFS{playerProfilesJson} = '{"aa:bb:cc:11:22:99":"default"}';
    local $main::PREFS{profilesJson} = '[{"id":"default","name":"Default Flow","mixSource":"audiomuse","ezMode":0,"ezLevel":4,"minRating":60}]';

    my $ezGetRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebProfileEz($ezClient, {}, undef, MockHttpConn->new('GET'), $ezGetRes);
    is($ezGetRes->code, 405, 'v1.8.0 _handleWebProfileEz rejects GET with HTTP 405');

    my $ezPostRes = MockWebResponse->new;
    my $ezPostBody = Plugins::OmniFlow::Plugin::_handleWebProfileEz(
        $ezClient,
        { player => 'aa:bb:cc:11:22:99', ezMode => '1', ezLevel => '7' },
        undef,
        MockHttpConn->new('POST'),
        $ezPostRes
    );
    is($ezPostRes->code, 200, 'v1.8.0 _handleWebProfileEz POST succeeds with HTTP 200');
    ok(ref $ezPostBody eq 'SCALAR' && $$ezPostBody =~ /"status":"ok"/ && $$ezPostBody =~ /"ezMode":(?:1|true)/ && $$ezPostBody =~ /"ezLevel":7/,
        'v1.8.0 _handleWebProfileEz returns updated ezMode and ezLevel');

    my $feedAfterEz = Plugins::OmniFlow::Plugin::getLiveDstmFeed('aa:bb:cc:11:22:99');
    is($feedAfterEz->{activeEzMode}, 1, 'v1.8.0 getLiveDstmFeed reports updated activeEzMode');
    is($feedAfterEz->{activeEzLevel}, 7, 'v1.8.0 getLiveDstmFeed reports updated activeEzLevel');
    is($feedAfterEz->{activeMixSource}, 'audiomuse', 'v1.8.0 getLiveDstmFeed reports activeMixSource');
    is($main::PREFS{minRating}, 0, 'v1.8.0 updating default profile via Live EZ syncs top-level minRating');

    # ezBackup preserves manual settings (e.g. AudioMuse CLAP engine + prompt + minRating) across EZ ON -> level change -> EZ OFF
    {
        local $main::PREFS{defaultProfileId} = 'default';
        local $main::PREFS{playerProfilesJson} = '{"aa:bb:cc:11:22:99":"default"}';
        local $main::PREFS{profilesJson} = '[{"id":"default","name":"Default Flow","mixSource":"audiomuse","ezMode":0,"ezLevel":4,"minRating":70,"audiomuseEngine":"clap","audiomuseTextQuery":"warm late night jazz"}]';

        my $onRes = Plugins::OmniFlow::EzMode::setProfileEzSettings({
            player  => 'aa:bb:cc:11:22:99',
            ezMode  => 1,
            ezLevel => 4,
        });
        is($onRes->{ezMode}, 1, 'v1.8.0 ezBackup test enables EZ Mode');
        is($main::PREFS{audiomuseEngine}, 'musicnn', 'v1.8.0 enabling EZ applies MusiCNN to default prefs');
        is($main::PREFS{audiomuseTextQuery}, '', 'v1.8.0 enabling EZ clears CLAP prompt on active profile');

        # Switching level while EZ is active preserves original ezBackup & survives _sanitizeProfile
        Plugins::OmniFlow::EzMode::setProfileEzSettings({
            player  => 'aa:bb:cc:11:22:99',
            ezMode  => 1,
            ezLevel => 6,
        });
        my $midProfiles = Plugins::OmniFlow::Plugin::_getProfiles();
        is($midProfiles->[0]{ezBackup}{audiomuseEngine}, 'clap', 'v1.8.0 _sanitizeProfile retains ezBackup AudioMuse engine across level changes');
        is($midProfiles->[0]{ezBackup}{audiomuseTextQuery}, 'warm late night jazz', 'v1.8.0 _sanitizeProfile retains ezBackup CLAP text query');

        my $offRes = Plugins::OmniFlow::EzMode::setProfileEzSettings({
            player => 'aa:bb:cc:11:22:99',
            ezMode => 0,
        });
        is($offRes->{ezMode}, 0, 'v1.8.0 disabling EZ Mode succeeds');
        is($offRes->{restored}, 1, 'v1.8.0 disabling EZ Mode reports restored=1');
        is($offRes->{profile}{minRating}, 70, 'v1.8.0 disabling EZ Mode restores manual minRating');
        is($offRes->{profile}{audiomuseEngine}, 'clap', 'v1.8.0 disabling EZ Mode restores manual AudioMuse engine');
        is($offRes->{profile}{audiomuseTextQuery}, 'warm late night jazz', 'v1.8.0 disabling EZ Mode restores manual CLAP prompt');
        is($main::PREFS{minRating}, 70, 'v1.8.0 disabling EZ Mode restores top-level minRating pref');
        is($main::PREFS{audiomuseEngine}, 'clap', 'v1.8.0 disabling EZ Mode restores top-level AudioMuse engine pref');
        is($main::PREFS{audiomuseTextQuery}, 'warm late night jazz', 'v1.8.0 disabling EZ Mode restores top-level CLAP prompt pref');
    }

    # Empty popularity cache: EZ Level 1 and Level 2 fail open during warmup instead of rejecting to 0 tracks
    my $emptyPopCache = Slim::Utils::Cache->new('omniflow');
    for my $lvl (1, 2) {
        local $emptyPopCache->{store} = {};
        local $main::NEXT_HTTP_BODY = '{"data":[]}';
        my $ecSeed = MockTrack->new(url => 'file:///music/Jazz/SeedHit.flac', title => 'Seed Hit', artist => 'Bill Withers', genre => 'Jazz', secs => 220);
        my $ecCand = MockTrack->new(url => 'file:///music/Jazz/WarmupCand.flac', title => 'Warmup Candidate', artist => 'Nina Simone', genre => 'Jazz', secs => 210);
        local $main::MOCK_PERSISTENT{$ecCand->url} = { rating => 85 };
        my $ecProf = Plugins::OmniFlow::EzMode::applyPreset(Plugins::OmniFlow::Plugin::_buildLegacyProfile(), $lvl);
        my @ecDelivered;
        my $ecState = {
            client => $ezClient,
            cb => sub { my ($c, $tracks) = @_; push @ecDelivered, @$tracks if $tracks; },
            finalized => 0,
            dryRun => 1,
            profile => $ecProf,
            libraryId => '',
            seeds => [$ecSeed],
            attempt => 0,
            maxRetries => 0,
            wanted => 2,
            unratedSlots => 0,
            selected => [],
            fallbackUnrated => [],
            seenUrls => { $ecSeed->url => 1 },
            skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, artistFocus => 0, cooldown => 0 },
        };
        Plugins::OmniFlow::Plugin::_evaluateCandidateTracks(
            $ecState, $ecSeed,
            [{ lmsPath => '/music/Jazz/WarmupCand.flac', url => $ecCand->url, track => $ecCand }],
            'MusicIP'
        );
        Plugins::OmniFlow::Plugin::_finalizeSelection($ecState);
        is($ecState->{skipStats}{notPopular}, 0, "v1.8.0 EZ level $lvl fails open with empty popularity cache (0 notPopular skips)");
        is(scalar(@{$ecState->{selected}}), 1, "v1.8.0 EZ level $lvl selects eligible track even with empty popularity cache");
    }

    # Unrated-only library regression: EZ L1/L2 (artist_hits + ratio), L6 (deep_cuts + 1/2 ratio), and manual artist_hits + ratio
    # must never deadlock at 0 (or short on L6), while stop_strict stays 0 and low-rated tracks (< minRating) stay blocked.
    {
        my $uSeed = MockTrack->new(url => 'file:///music/Pop/UnrSeed.flac', title => 'Unr Seed', artist => 'Unknown Seed', genre => 'Pop', secs => 200);
        my $uC1   = MockTrack->new(url => 'file:///music/Pop/UnrC1.flac',   title => 'Unr Cand 1', artist => 'Unknown Artist One', genre => 'Pop', secs => 210);
        my $uC2   = MockTrack->new(url => 'file:///music/Pop/UnrC2.flac',   title => 'Unr Cand 2', artist => 'Unknown Artist Two', genre => 'Pop', secs => 215);
        my $uLow  = MockTrack->new(url => 'file:///music/Pop/LowCand.flac', title => 'Low Rated', artist => 'Unknown Artist Three', genre => 'Pop', secs => 205);
        local $main::MOCK_PERSISTENT{$uLow->url} = { rating => 40 };
        local $main::NEXT_HTTP_BODY = '{"data":[]}';
        local $emptyPopCache->{store} = {};
        my $runUnrCase = sub {
            my ($prof, $slots, $dry) = @_;
            my @deliv;
            my $st = {
                client                     => $ezClient,
                cb                         => sub { my ($c, $tracks) = @_; push @deliv, @$tracks if $tracks; },
                finalized                  => 0,
                dryRun                     => ($dry ? 1 : 0),
                profile                    => $prof,
                libraryId                  => '',
                seeds                      => [$uSeed],
                attempt                    => 0,
                maxRetries                 => 0,
                wanted                     => 2,
                unratedSlots               => $slots,
                selected                   => [],
                fallbackUnrated            => [],
                deferredArtistFocusRated   => [],
                deferredArtistFocusUnrated => [],
                seenUrls                   => { $uSeed->url => 1 },
                skipStats                  => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, artistFocus => 0, cooldown => 0 },
            };
            Plugins::OmniFlow::Plugin::_evaluateCandidateTracks(
                $st, $uSeed,
                [
                    { lmsPath => '/music/Pop/LowCand.flac', url => $uLow->url, track => $uLow },
                    { lmsPath => '/music/Pop/UnrC1.flac',   url => $uC1->url,  track => $uC1 },
                    { lmsPath => '/music/Pop/UnrC2.flac',   url => $uC2->url,  track => $uC2 },
                ],
                'MusicIP'
            );
            Plugins::OmniFlow::Plugin::_finalizeSelection($st);
            return ($st, \@deliv);
        };
        for my $lvl (1, 2) {
            my $p = Plugins::OmniFlow::EzMode::applyPreset(Plugins::OmniFlow::Plugin::_buildLegacyProfile(), $lvl);
            $p->{artistCooldown} = 0; $p->{albumCooldown} = 0; $p->{trackCooldown} = 0; $p->{genreCooldown} = 0;
            my ($st) = $runUnrCase->($p, 0, 0);
            is(scalar(@{$st->{selected}}), 2, "v1.8.0 EZ level $lvl fills 2 tracks on unrated library (no artist_hits+ratio deadlock)");
            ok(!(grep { $_->url eq $uLow->url } @{$st->{selected}}), "v1.8.0 EZ level $lvl never selects low-rated track during unrated fallback");
        }
        my $p6 = Plugins::OmniFlow::EzMode::applyPreset(Plugins::OmniFlow::Plugin::_buildLegacyProfile(), 6);
        $p6->{artistCooldown} = 0; $p6->{albumCooldown} = 0; $p6->{trackCooldown} = 0; $p6->{genreCooldown} = 0;
        my ($st6) = $runUnrCase->($p6, 1, 0);
        is(scalar(@{$st6->{selected}}), 2, 'v1.8.0 EZ level 6 fills 2 tracks (not 1) on unrated library');

        my $pMan = {
            %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()},
            minRating => 60, unratedMode => 'ratio', unratedRatioCount => 1, unratedRatioInterval => 5,
            artistTrackFocus => 'artist_hits', artistTopLimit => 5, popularityMode => 'off',
            fallbackBehavior => 'retry_next_seed',
            artistCooldown => 0, albumCooldown => 0, trackCooldown => 0, genreCooldown => 0,
        };
        my ($stMan) = $runUnrCase->($pMan, 0, 0);
        is(scalar(@{$stMan->{selected}}), 2, 'v1.8.0 manual artist_hits+ratio fills 2 tracks on unrated library');
        my $pStrict = { %$pMan, fallbackBehavior => 'stop_strict' };
        my ($stStrict) = $runUnrCase->($pStrict, 0, 0);
        is(scalar(@{$stStrict->{selected}}), 0, 'v1.8.0 manual artist_hits+ratio under stop_strict stays at 0 tracks');
    }
}

# --- v1.9.0 Hits Mix: 0-100 similar artists, multi-artist basket, consensus boost, version preference, DSTM & one-shot playlist ---
{
    ok(defined &Plugins::OmniFlow::HitsMix::clampHitsSimilarCount, 'v1.9.0 HitsMix::clampHitsSimilarCount exists');
    is(Plugins::OmniFlow::HitsMix::clampHitsSimilarCount(undef), 12, 'v1.9.0 clampHitsSimilarCount(undef) defaults to 12');
    is(Plugins::OmniFlow::HitsMix::clampHitsSimilarCount(0), 0, 'v1.9.0 clampHitsSimilarCount(0) allows basket-only');
    is(Plugins::OmniFlow::HitsMix::clampHitsSimilarCount(35), 35, 'v1.9.0 clampHitsSimilarCount(35) supports values higher than 12');
    is(Plugins::OmniFlow::HitsMix::clampHitsSimilarCount(250), 100, 'v1.9.0 clampHitsSimilarCount(250) clamps to 100');
    is(Plugins::OmniFlow::HitsMix::clampHitsPlaylistLength(40), 40, 'v1.9.0 clampHitsPlaylistLength(40) keeps 40');
    is(Plugins::OmniFlow::HitsMix::clampHitsPlaylistLength(2), 5, 'v1.9.0 clampHitsPlaylistLength(2) clamps to 5');
    is(Plugins::OmniFlow::HitsMix::clampHitsPlaylistLength(999), 500, 'v1.9.0 clampHitsPlaylistLength(999) clamps to 500');
    is(Plugins::OmniFlow::HitsMix::normalizeSongVersionPreference('greatest_hits'), 'greatest_hits', 'v1.9.0 normalizeSongVersionPreference greatest_hits');
    is(Plugins::OmniFlow::HitsMix::normalizeSongVersionPreference('STUDIO'), 'studio', 'v1.9.0 normalizeSongVersionPreference case-insensitive studio');
    is(Plugins::OmniFlow::HitsMix::normalizeSongVersionPreference('bogus'), 'none', 'v1.9.0 normalizeSongVersionPreference bogus -> none');

    # Song version preference selection across 4 copies of the same song
    my $vStudio = MockTrack->new(id => 9101, url => 'file:///music/V/studio.flac', title => 'Blue Monday', artist => 'New Order', album => 'Power Corruption & Lies', year => 1983, secs => 440, compilation => 0);
    my $vGH     = MockTrack->new(id => 9102, url => 'file:///music/V/gh.flac',     title => 'Blue Monday', artist => 'New Order', album => 'Greatest Hits', year => 1995, secs => 440, compilation => 1);
    my $vLive   = MockTrack->new(id => 9103, url => 'file:///music/V/live.flac',   title => 'Blue Monday (Live)', artist => 'New Order', album => 'Live in London', year => 1999, secs => 450, compilation => 0);
    my $vDeluxe = MockTrack->new(id => 9104, url => 'file:///music/V/deluxe.flac', title => 'Blue Monday (2009 Remaster)', artist => 'New Order', album => 'Substance Deluxe', year => 2009, secs => 445, compilation => 0);
    my $vMeta = {
        $vStudio->url => { rating => 75 },
        $vGH->url     => { rating => 70 },
        $vLive->url   => { rating => 60 },
        $vDeluxe->url => { rating => 100 },
    };
    my $allV = [$vLive, $vDeluxe, $vGH, $vStudio];
    is(Plugins::OmniFlow::HitsMix::selectPreferredVersionTracks($allV, 'greatest_hits', $vMeta)->[0]->url, $vGH->url, 'v1.9.0 greatest_hits prefers Greatest Hits compilation copy');
    is(Plugins::OmniFlow::HitsMix::selectPreferredVersionTracks($allV, 'studio', $vMeta)->[0]->url, $vStudio->url, 'v1.9.0 studio prefers original non-compilation studio album copy');
    is(Plugins::OmniFlow::HitsMix::selectPreferredVersionTracks($allV, 'highest_rated', $vMeta)->[0]->url, $vDeluxe->url, 'v1.9.0 highest_rated prefers 100-rated copy');
    is(Plugins::OmniFlow::HitsMix::selectPreferredVersionTracks($allV, 'earliest', $vMeta)->[0]->url, $vStudio->url, 'v1.9.0 earliest prefers 1983 release');

    # Track Mode sortResolvedByVersionPref bubbles preferred copy first
    my $sortedRes = Plugins::OmniFlow::HitsMix::sortResolvedByVersionPref(
        [{ url => $vLive->url, track => $vLive }, { url => $vGH->url, track => $vGH }, { url => $vStudio->url, track => $vStudio }],
        { songVersionPreference => 'greatest_hits' }
    );
    is($sortedRes->[0]{url}, $vGH->url, 'v1.9.0 sortResolvedByVersionPref bubbles Greatest Hits copy ahead in Track Mode');

    # Basket CRUD + dedupe + persistence
    my $hmClient = MockClient->new('player:hitsmix');
    Plugins::OmniFlow::HitsMix::clearBasket($hmClient);
    is(scalar(@{Plugins::OmniFlow::HitsMix::getBasket($hmClient)}), 0, 'v1.9.0 clearBasket empties player basket');
    Plugins::OmniFlow::HitsMix::addToBasket($hmClient, 'Radiohead');
    Plugins::OmniFlow::HitsMix::addToBasket($hmClient, 'radiohead');
    Plugins::OmniFlow::HitsMix::addToBasket($hmClient, 'Interpol');
    my $bList = Plugins::OmniFlow::HitsMix::getBasket($hmClient);
    is(scalar(@$bList), 2, 'v1.9.0 basket deduplicates artists case-insensitively');
    Plugins::OmniFlow::HitsMix::removeFromBasket($hmClient, 'RADIOHEAD');
    $bList = Plugins::OmniFlow::HitsMix::getBasket($hmClient);
    is(scalar(@$bList), 1, 'v1.9.0 removeFromBasket removes matching artist');
    is($bList->[0], 'Interpol', 'v1.9.0 remaining basket artist is Interpol');

    # Multi-seed similar artist consensus boost + count > 12 (20)
    my @simA = ('Shared Star', map { "SimA $_" } (1 .. 15));
    my @simB = ('Shared Star', map { "SimB $_" } (1 .. 15));
    my $hmSimStore = {
        'sim_artists_lastfm_radiohead' => \@simA,
        'sim_artists_lastfm_interpol'  => \@simB,
    };
    no warnings 'redefine';
    local *Plugins::OmniFlow::ExternalData::_cacheGet = sub {
        my ($k) = @_;
        return $hmSimStore->{$k};
    };
    my $pool20 = Plugins::OmniFlow::HitsMix::buildSimilarArtistPool(['Radiohead', 'Interpol'], 20, { dryRun => 1 });
    is(scalar(@$pool20), 22, 'v1.9.0 buildSimilarArtistPool returns 2 seeds + 20 similar artists (> 12)');
    is($pool20->[2]{artistName}, 'Shared Star', 'v1.9.0 multi-seed consensus ranks shared similar artist first');
    is($pool20->[2]{sharedVotes}, 2, 'v1.9.0 shared similar artist records 2 seed votes');
    my $pool0 = Plugins::OmniFlow::HitsMix::buildSimilarArtistPool(['Radiohead', 'Interpol'], 0, { dryRun => 1 });
    is(scalar(@$pool0), 2, 'v1.9.0 buildSimilarArtistPool with similarCount=0 returns basket artists only');

    # DSTM continuous hits_mix + one-shot buildOneShotHitsPlaylist with version preference
    {
        my $tR1 = MockTrack->new(id => 9201, url => 'file:///music/HM/r1.flac', title => 'Creep', artist => 'Radiohead', album => 'Pablo Honey', year => 1993, secs => 230, compilation => 0);
        my $tR1gh = MockTrack->new(id => 9202, url => 'file:///music/HM/r1gh.flac', title => 'Creep', artist => 'Radiohead', album => 'Best Of', year => 2008, secs => 230, compilation => 1);
        my $tI1 = MockTrack->new(id => 9203, url => 'file:///music/HM/i1.flac', title => 'Evil', artist => 'Interpol', album => 'Antics', year => 2004, secs => 215, compilation => 0);
        my $tS1 = MockTrack->new(id => 9204, url => 'file:///music/HM/s1.flac', title => 'Starlight', artist => 'Shared Star', album => 'First LP', year => 2006, secs => 220, compilation => 0);
        my @hmLib = ($tR1, $tR1gh, $tI1, $tS1);
        no warnings 'redefine';
        local *Slim::Schema::search = sub {
            my ($pkg, $entity) = @_;
            return undef if defined $entity && $entity eq 'Contributor';
            my $idx = 0;
            return bless { next_cb => sub { return $idx < @hmLib ? $hmLib[$idx++] : undef } }, 'MockResultSetFn';
        };
        local *Plugins::OmniFlow::Albums::_getLocalTracksForArtist = sub {
            my ($art) = @_;
            my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($art);
            my @matched = grep { Plugins::OmniFlow::Plugin::_normalizeArtistKey($_->artistName || '') eq $k } @hmLib;
            return \@matched;
        };
        local $main::MOCK_PERSISTENT{$tR1->url}   = { rating => 80 };
        local $main::MOCK_PERSISTENT{$tR1gh->url} = { rating => 80 };
        local $main::MOCK_PERSISTENT{$tI1->url}   = { rating => 80 };
        local $main::MOCK_PERSISTENT{$tS1->url}   = { rating => 80 };

        Plugins::OmniFlow::HitsMix::setBasket($hmClient, ['Radiohead', 'Interpol']);
        my $osRes = Plugins::OmniFlow::HitsMix::buildOneShotHitsPlaylist({
            client            => $hmClient,
            similarCount      => 5,
            playlistLength    => 10,
            versionPreference => 'greatest_hits',
            dryRun            => 1,
        });
        is($osRes->{status}, 'ok', 'v1.9.0 buildOneShotHitsPlaylist succeeds from player basket');
        is($osRes->{count}, 3, 'v1.9.0 buildOneShotHitsPlaylist deduplicates song copies and returns 3 unique tracks');
        ok((scalar(grep { $_->{url} eq $tR1gh->url } @{$osRes->{tracks}}) == 1), 'v1.9.0 one-shot playlist picks Greatest Hits copy when preferred');

        my @dstmOut;
        my $hmState = {
            client       => $hmClient,
            cb           => sub { my ($c, $urls) = @_; push @dstmOut, @$urls if $urls; },
            finalized    => 0,
            dryRun       => 1,
            wanted       => 2,
            unratedSlots => 0,
            profile      => { %{Plugins::OmniFlow::Plugin::_buildLegacyProfile()}, mixSource => 'hits_mix', hitsSimilarCount => 5, songVersionPreference => 'studio', artistCooldown => 1 },
            seedTracks   => [$tR1],
            cooldownSnap => { seen => {}, songKeys => {}, combined => [] },
            selected     => [],
            skipStats    => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, notPopular => 0, artistFocus => 0, cooldown => 0 },
        };
        Plugins::OmniFlow::HitsMix::finalizeHitsMixSelection($hmState);
        is(scalar(@{$hmState->{selected}}), 2, 'v1.9.0 continuous DSTM hits_mix selects 2 interleaved tracks');
        ok((scalar(@{$hmState->{selected}}) == 2 && $hmState->{selected}[0]->artistName ne $hmState->{selected}[1]->artistName), 'v1.9.0 continuous DSTM hits_mix interleaves different artists');
    }

    # Web handler POST enforcement
    my $hmGetRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebHitsBuild(
        $hmClient, { player => 'player:hitsmix' },
        undef,
        MockHttpConn->new('GET'), $hmGetRes
    );
    is($hmGetRes->code, 405, 'v1.9.0 _handleWebHitsBuild rejects GET with HTTP 405');
    my $bGetRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebHitsBasket(
        $hmClient, { player => 'player:hitsmix', action => 'clear' },
        undef,
        MockHttpConn->new('GET'), $bGetRes
    );
    is($bGetRes->code, 405, 'v1.9.0 _handleWebHitsBasket rejects non-POST mutation with HTTP 405');
    my $bReadRes = MockWebResponse->new;
    Plugins::OmniFlow::Plugin::_handleWebHitsBasket(
        $hmClient, { player => 'player:hitsmix', action => 'get' },
        undef,
        MockHttpConn->new('GET'), $bReadRes
    );
    is($bReadRes->code, 200, 'v1.9.0 _handleWebHitsBasket allows GET read with HTTP 200');

    # v1.9.1 regressions: Deezer keyless similar artists, proven playlist play order, and dynamic TrackInfo full-basket OPML menu
    {
        my $dzRel = Plugins::OmniFlow::ExternalData::_extractDeezerRelatedArtists({
            data => [{ id => 1, name => 'Wilco' }, { id => 2, name => 'Sturgill Simpson' }, { id => 3, name => 'wilco' }],
        });
        is(scalar(@$dzRel), 2, 'v1.9.1 _extractDeezerRelatedArtists extracts and deduplicates Deezer related artists');
        is($dzRel->[0], 'Wilco', 'v1.9.1 _extractDeezerRelatedArtists keeps first artist name');

        my @playCmds;
        local $main::EXECUTED_COMMANDS_OVERRIDE;
        {
            no warnings 'redefine';
            local *MockClient::execute = sub {
                my ($self, $cmd) = @_;
                push @playCmds, $cmd;
                return 1;
            };
            my $pTrack1 = MockTrack->new(id => 991, url => 'file:///music/JI/track1.flac', title => 'Cover Me Up', artist => 'Jason Isbell', album => 'Southeastern', year => 2013);
            my $pTrack2 = MockTrack->new(id => 992, url => 'file:///music/JI/track2.flac', title => '24 Frames', artist => 'Jason Isbell', album => 'Something More', year => 2015);
            my @pLib = ($pTrack1, $pTrack2);
            local *Slim::Schema::search = sub {
                my ($pkg, $entity) = @_;
                return undef if defined $entity && $entity eq 'Contributor';
                my $idx = 0;
                return bless { next_cb => sub { return $idx < @pLib ? $pLib[$idx++] : undef } }, 'MockResultSetFn';
            };
            local *Plugins::OmniFlow::Albums::_getLocalTracksForArtist = sub {
                my ($art) = @_;
                my $k = Plugins::OmniFlow::Plugin::_normalizeArtistKey($art);
                my @matched = grep { Plugins::OmniFlow::Plugin::_normalizeArtistKey($_->artistName || '') eq $k } @pLib;
                return \@matched;
            };
            local *Plugins::OmniFlow::ExternalData::_cacheGet = sub { return undef; };
            local $main::MOCK_PERSISTENT{$pTrack1->url} = { rating => 80 };
            local $main::MOCK_PERSISTENT{$pTrack2->url} = { rating => 80 };

            my $liveRes = Plugins::OmniFlow::HitsMix::buildOneShotHitsPlaylist({
                client         => $hmClient,
                artists        => ['Jason Isbell'],
                similarCount   => 12,
                playlistLength => 10,
                replace        => 1,
                play           => 1,
            });
            is($liveRes->{status}, 'ok', 'v1.9.1 buildOneShotHitsPlaylist starts playback cleanly');
            is($liveRes->{pendingSimilar}, 1, 'v1.9.1 buildOneShotHitsPlaylist flags pendingSimilar when cache is cold');
            is($playCmds[0][1], 'clear', 'v1.9.1 playback clears queue first');
            is($playCmds[1][1], 'play', 'v1.9.1 playback uses proven playlist play for track 0');
            is($playCmds[2][1], 'add', 'v1.9.1 playback uses playlist add for remaining tracks');

            Plugins::OmniFlow::HitsMix::setBasket($hmClient, ['Jason Isbell', 'Genesis']);
            my $ti = Plugins::OmniFlow::HitsMix::buildTrackInfoMenuItem($hmClient, $pTrack1->url, $pTrack1);
            is(ref $ti->{url}, 'CODE', 'v1.9.1 TrackInfo Hits Mix menu uses dynamic url callback');
            my $menuFeed = $ti->{url}->($hmClient, undef);
            is($menuFeed->{type}, 'opml', 'v1.9.1 TrackInfo Hits Mix callback returns OPML submenu');
            ok((scalar(grep { ($_->{name} || '') =~ /Basket \(2/ } @{$menuFeed->{items}}) == 1), 'v1.9.1 TrackInfo Hits Mix submenu exposes full Basket (2) entry');
            ok((scalar(grep { ($_->{name} || '') =~ /Add Hits Mix to playlist/i || ($_->{name} || '') =~ /wachtrij/i } @{$menuFeed->{items}}) >= 1), 'v1.9.1 TrackInfo Hits Mix submenu offers non-destructive queue option');
            my ($basketItem) = grep { ($_->{name} || '') =~ /Basket \(2/ } @{$menuFeed->{items}};
            my $basketFeed = $basketItem->{url}->($hmClient, undef);
            ok((scalar(@{$basketFeed->{items}}) >= 3), 'v1.9.1 Basket submenu lists all artists plus Clear basket');
            ok((scalar(grep { ($_->{name} || '') =~ /Genesis/ } @{$basketFeed->{items}}) == 1), 'v1.9.1 Basket submenu displays Genesis');
        }
    }
}

print "1..$tests\n";
exit($failures ? 1 : 0);
