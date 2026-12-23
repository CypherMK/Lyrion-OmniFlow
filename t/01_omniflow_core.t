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
    is($st->{timeLimitSec}, 30, 'dry-run defaults/accepts 30s time limit');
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
    is($autoSt->{timeLimitSec}, 30, 'dry-run defaults to 30s when timeLimitSec omitted');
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
    for my $i (1 .. 18) {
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
}

print "1..$tests\n";
exit($failures ? 1 : 0);
