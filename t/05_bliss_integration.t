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
    $got = '' unless defined $got;
    $exp = '' unless defined $exp;
    ok($got eq $exp, "$name (got='$got', expected='$exp')");
}

my $seed = MockTrack->new(id => 1, url => 'file:///music/Albums/Test/01.flac', title => 'Seed', artist => 'Artist');
$main::TRACKS_BY_URL{$seed->url} = $seed;

# 1. Bliss relative path conversion
is(Plugins::OmniFlow::Plugin::_trackToBlissPath($seed, ['/music']), 'Albums/Test/01.flac', 'trackToBlissPath strips media dir');

# 2. Empty Bliss seed path skips request without sending tracks:[""]
my $empty_seed = MockTrack->new(id => 2, url => 'file:///', title => 'Empty', artist => 'Artist');
my $client = MockClient->new('11:22:33:44:55:66');
$main::LAST_HTTP_POST = undef;
my $cb_count = 0;
my $state_empty = {
    client => $client,
    cb => sub { $cb_count++; },
    finalized => 0,
    profile => { mixSource => 'bliss', mixSize => 80, tracksToAdd => 2, fallbackBehavior => 'retry_next_seed' },
    seeds => [$empty_seed],
    attempt => 0,
    maxRetries => 1,
    wanted => 2,
    selected => [],
    fallbackUnrated => [],
    seenUrls => {},
    triedSeeds => {},
    skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, cooldown => 0 },
};
Plugins::OmniFlow::Plugin::_fetchBlissMix($state_empty);
ok(!defined $main::LAST_HTTP_POST, 'fetchBlissMix does not POST empty relative seed path');
is($cb_count, 1, 'fetchBlissMix finalizes safely after empty seed path');

# 3. HTTP 500 does NOT set blissHttpUnreachable, and count clamp logs ONLY ONCE across retries
$main::PREFS{blissHost} = '192.168.1.99';
$main::PREFS{blissPort} = 12000;
@main::LOG_MESSAGES = ();
$main::NEXT_HTTP_ERROR = '500 Internal Server Error';
my $state_500 = {
    client => $client,
    cb => sub {},
    finalized => 0,
    profile => { mixSource => 'bliss', mixSize => 80, tracksToAdd => 2, fallbackBehavior => 'retry_next_seed' },
    seeds => [$seed],
    attempt => 0,
    maxRetries => 2,
    wanted => 2,
    selected => [],
    fallbackUnrated => [],
    seenUrls => {},
    triedSeeds => {},
    skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, cooldown => 0 },
};
Plugins::OmniFlow::Plugin::_fetchBlissMix($state_500);
ok(!$state_500->{blissHttpUnreachable}, 'HTTP 500 does not flip blissHttpUnreachable');
ok(defined $main::LAST_HTTP_POST && scalar($main::LAST_HTTP_POST->{body} =~ /"count":50\b/), 'fetchBlissMix clamps count > 50 to 50');
my $clamp_logs = scalar grep { $_->[1] =~ /clamped from 80 to 50/i } @main::LOG_MESSAGES;
is($clamp_logs, 1, 'fetchBlissMix logs count clamp only once per mix state');

# 4. Async exception inside Bliss HTTP response callback still unlocks DSTM via empty callback
my $async_err_calls = 0;
my $async_err_urls;
$main::NEXT_HTTP_BODY = "Albums/Test/01.flac\n";
my $state_async = {
    client => $client,
    cb => sub { $async_err_calls++; $async_err_urls = $_[1]; },
    finalized => 0,
    profile => { mixSource => 'bliss', mixSize => 50, tracksToAdd => 2, fallbackBehavior => 'retry_next_seed' },
    seeds => [$seed],
    attempt => 0,
    maxRetries => 1,
    wanted => 2,
    selected => [],
    fallbackUnrated => [],
    seenUrls => {},
    triedSeeds => {},
    skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, cooldown => 0 },
};
{
    no warnings 'redefine';
    local *Plugins::OmniFlow::Plugin::_evaluateCandidateTracks = sub { die "async bliss boom" };
    Plugins::OmniFlow::Plugin::_fetchBlissMix($state_async);
}
is($async_err_calls, 1, 'async exception in Bliss HTTP callback still fires DSTM callback once');
ok(ref $async_err_urls eq 'ARRAY' && @$async_err_urls == 0, 'async exception in Bliss HTTP callback returns empty list');

# 5. _finalizeSelection is idempotent (callback fires once)
my $fin_calls = 0;
my $state_fin = {
    client => $client,
    cb => sub { $fin_calls++; },
    finalized => 0,
    profile => { mixSource => 'bliss', unratedMode => 'exclude', fallbackBehavior => 'retry_next_seed', minRating => 60 },
    seeds => [$seed],
    attempt => 1,
    maxRetries => 1,
    wanted => 2,
    selected => [],
    fallbackUnrated => [],
    skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, cooldown => 0 },
};
Plugins::OmniFlow::Plugin::_finalizeSelection($state_fin);
Plugins::OmniFlow::Plugin::_finalizeSelection($state_fin);
is($fin_calls, 1, 'finalizeSelection invokes callback only once');

# 6. _fetchBlissViaDstmPlugin registers watchdog timer and resolves on timeout
@main::TIMERS = ();
{
    package Plugins::BlissMixer::Plugin;
    sub _dstmMix { return 1; } # intentionally never calls callback
}
my $wd_cb = 0;
my $state_wd = {
    client => $client,
    cb => sub { $wd_cb++; },
    finalized => 0,
    profile => { mixSource => 'bliss', mixGenre => 0, tracksToAdd => 2, fallbackBehavior => 'retry_next_seed' },
    seeds => [$seed],
    attempt => 1,
    maxRetries => 1,
    wanted => 2,
    selected => [],
    fallbackUnrated => [],
    seenUrls => {},
    skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, cooldown => 0 },
};
my $started = Plugins::OmniFlow::Plugin::_fetchBlissViaDstmPlugin($state_wd, $seed);
is($started, 1, 'fetchBlissViaDstmPlugin starts fallback');
is(scalar(@main::TIMERS), 1, 'fetchBlissViaDstmPlugin schedules watchdog timer');
$main::TIMERS[0]{sub}->();
is($wd_cb, 1, 'watchdog callback completes DSTM request if BlissMixer hangs');

# 7. API checks replacing brittle source regexes
ok(Plugins::OmniFlow::Plugin->can('_diagnoseBlissDb'), 'Plugin defines read-only _diagnoseBlissDb');
ok(!Plugins::OmniFlow::Plugin->can('_diagnoseAndRescueBlissDb'), 'Plugin removes random-seed _diagnoseAndRescueBlissDb');

# 8. Album Mode multi-seed rotation across HTTP-to-CLI fallback
{
    no warnings 'redefine';
    local $main::PREFS{blissHost} = '192.168.1.99';
    local $main::PREFS{blissPort} = 12000;
    local $Slim::Utils::PluginManager::ENABLED{'Plugins::BlissMixer::Plugin'} = 1;
    my @cliSeeds = map {
        MockTrack->new(id => 70 + $_, url => "file:///music/Albums/Multi/$_.flac", title => "M$_", artist => 'MultiArt', album => 'MultiLP')
    } (1 .. 3);
    my @cliSeedIds;
    my $postErrCb;
    local *Slim::Networking::SimpleAsyncHTTP::new = sub {
        my ($cls, $okCb, $errCb) = @_;
        $postErrCb = $errCb;
        return bless {}, $cls;
    };
    local *Slim::Networking::SimpleAsyncHTTP::post = sub { return 1; };
    my $stAlbCli = {
        client => $client,
        cb => sub {},
        finalized => 0,
        albumMode => 1,
        albumSeedMode => 'album',
        seedAlbumKey => 'name:multilp|multiart',
        albumVotes => {},
        profile => { mixSource => 'bliss', mixSize => 50, tracksToAdd => 2, fallbackBehavior => 'widen_variety', playbackMode => 'albums' },
        seeds => \@cliSeeds,
        attempt => 0,
        maxRetries => 1,
        wanted => 2,
        selected => [],
        fallbackUnrated => [],
        seenUrls => {},
        triedSeeds => {},
        skipStats => { lines => 0, dups => 0, notInDb => 0, libraryView => 0, genre => 0, excluded => 0, duration => 0, repeatDays => 0, songVersion => 0, unrated => 0, unratedNoSlot => 0, ratingLow => 0, cooldown => 0 },
    };
    local *Plugins::OmniFlow::Plugin::_fetchBlissMixerCli = sub {
        my ($st, $tr) = @_;
        push @cliSeedIds, $tr->id;
        Plugins::OmniFlow::Plugin::_fetchNextMixBatch($st);
        return 1;
    };
    Plugins::OmniFlow::Plugin::_fetchBlissMix($stAlbCli);
    $postErrCb->(bless({}, 'MockHttpObj'), '404 Not Found', bless({ _code => 404 }, 'MockHttpRes')) if $postErrCb;
    is($stAlbCli->{maxRetries}, 3, 'Album Mode HTTP-to-CLI fallback expands maxRetries to scalar(@seeds)');
    is(join(',', @cliSeedIds), '71,72,73', 'Album Mode HTTP-to-CLI fallback iterates all spread album seeds via CLI');
}

# v1.6.1: Bliss CLI error bailout stops after 3 consecutive failures instead of retrying all seeds
{
    no warnings 'redefine', 'once';
    my $cliCalls = 0;
    my $finalized = 0;
    local *Plugins::OmniFlow::Plugin::_finalizeSelection = sub {
        $finalized++;
    };
    local *Slim::Control::Request::new = sub {
        die "simulated CLI failure";
    };
    my $errTrack = MockTrack->new(id => 991, url => 'file:///music/Err/01.flac', title => 'Err1', artist => 'ErrArt', album => 'ErrAlb', secs => 200);
    my $stErr = {
        client => bless({ _id => 'err-c' }, 'MockClient'),
        profile => { mixSource => 'bliss', mixSize => 25, tracksToAdd => 2 },
        seeds => [$errTrack],
        attempt => 0,
        maxRetries => 10,
        wanted => 2,
        selected => [],
        seenUrls => {},
        triedSeeds => {},
        skipStats => { lines => 0, dups => 0, notInDb => 0 },
    };
    local *Plugins::OmniFlow::Plugin::_fetchNextMixBatch = sub {
        my ($st) = @_;
        $cliCalls++;
        Plugins::OmniFlow::MixSource::Bliss::_fetchBlissMixerCli($st, $errTrack, 25, 'list', []);
    };
    Plugins::OmniFlow::MixSource::Bliss::_fetchBlissMixerCli($stErr, $errTrack, 25, 'list', []);
    is($stErr->{consecutiveMixErrors}, 3, 'Bliss CLI counts 3 consecutive failures before bailing out');
    is($cliCalls, 2, 'Bliss CLI stops retrying on the 3rd consecutive failure (not 10)');
    is($finalized, 1, 'Bliss CLI invokes _finalizeSelection once on 3rd consecutive failure');
}

print "1..$tests\n";
exit($failures ? 1 : 0);
