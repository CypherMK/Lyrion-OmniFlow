#!/usr/bin/env perl
use strict;
use warnings;
use File::Basename qw(dirname);
use Cwd qw(abs_path);

my $root = abs_path(dirname(__FILE__) . '/..');
unshift @INC, $root;

{
    package main;
    use constant WEBUI => 0;
}

our %PREFS;
our %CLIENT_PREFS;
our @CLIENTS;
our %TRACKS_BY_URL;
our %TRACKS_BY_ID;
our @PLAYLIST_ITEMS;
our $CURRENT_TRACK;
our $CURRENT_SONG;
our @MIXABLE_PROPS;
our $LAST_LOG_LEVEL = '';
our $LAST_HTTP_POST;
our $NEXT_HTTP_ERROR;
our $NEXT_HTTP_BODY = '';
our @REGISTERED_HANDLERS;
our @TIMERS;
our $LAST_DBI_ATTR;

{
    package MockTrack;
    sub new {
        my ($class, %args) = @_;
        return bless \%args, $class;
    }
    sub id         { return $_[0]->{id}; }
    sub url        { return $_[0]->{url}; }
    sub title      { return $_[0]->{title} || ''; }
    sub artistName { return $_[0]->{artist} || ''; }
    sub albumname  { return $_[0]->{album} || ''; }
    sub secs       { return defined $_[0]->{secs} ? $_[0]->{secs} : 200; }
    sub genre      { return undef; }
    sub album      { return undef; }
}

{
    package MockClientPrefs;
    sub new { my ($class, $cid) = @_; return bless { cid => $cid }, $class; }
    sub get { my ($self, $k) = @_; return $main::CLIENT_PREFS{$self->{cid}}{$k}; }
    sub set { my ($self, $k, $v) = @_; $main::CLIENT_PREFS{$self->{cid}}{$k} = $v; }
}

{
    package MockClient;
    sub new { my ($class, $id) = @_; return bless { id => $id }, $class; }
    sub id { return $_[0]->{id}; }
}

{
    package MockPrefsObj;
    sub new { my ($class, $ns) = @_; return bless { ns => $ns }, $class; }
    sub init {
        my ($self, $defaults) = @_;
        if (ref $defaults eq 'HASH') {
            for my $k (keys %$defaults) {
                $main::PREFS{$k} = $defaults->{$k} unless exists $main::PREFS{$k};
            }
        }
    }
    sub get    { my ($self, $k) = @_; return $main::PREFS{$k}; }
    sub set    { my ($self, $k, $v) = @_; $main::PREFS{$k} = $v; }
    sub client { my ($self, $c) = @_; return MockClientPrefs->new($c->id); }
}

{
    package MockLogger;
    sub new   { return bless {}, $_[0]; }
    sub info  {}
    sub warn  {}
    sub error {}
    sub debug {}
    sub is_debug { return $main::LAST_LOG_LEVEL eq 'DEBUG' ? 1 : 0; }
    sub level {
        my ($self, $lvl) = @_;
        $main::LAST_LOG_LEVEL = $lvl if defined $lvl;
        return $main::LAST_LOG_LEVEL;
    }
}

BEGIN {
    $INC{'Slim/Plugin/Base.pm'} = __FILE__;
    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = __FILE__;
    $INC{'Slim/Player/Playlist.pm'} = __FILE__;
    $INC{'Slim/Player/Client.pm'} = __FILE__;
    $INC{'Slim/Schema.pm'} = __FILE__;
    $INC{'Slim/Utils/Cache.pm'} = __FILE__;
    $INC{'Slim/Utils/Log.pm'} = __FILE__;
    $INC{'Slim/Utils/Misc.pm'} = __FILE__;
    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;
    $INC{'Slim/Utils/Strings.pm'} = __FILE__;
    $INC{'Slim/Utils/Timers.pm'} = __FILE__;
    $INC{'Slim/Utils/PluginManager.pm'} = __FILE__;
    $INC{'Slim/Plugin/DontStopTheMusic/Plugin.pm'} = __FILE__;
    $INC{'JSON/XS/VersionOneAndTwo.pm'} = __FILE__;
    $INC{'URI/Escape.pm'} = __FILE__;

    # Provide lightweight shims only on minimal Perl builds lacking core XS modules
    if (!eval { require Encode; 1 }) {
        $INC{'Encode.pm'} = __FILE__;
        eval 'package Encode; use constant FB_CROAK => 1; sub decode { $_[1] } sub encode { $_[1] } 1;';
    }
    if (!eval { require Scalar::Util; 1 }) {
        $INC{'Scalar/Util.pm'} = __FILE__;
        eval q{
            package Scalar::Util;
            use base 'Exporter';
            our @EXPORT_OK = qw(blessed);
            sub blessed {
                my $r = ref($_[0]);
                return undef unless $r;
                return undef if $r =~ /^(?:SCALAR|ARRAY|HASH|CODE|REF|GLOB|LVALUE|FORMAT|IO|VSTRING|Regexp)$/;
                return $r;
            }
            1;
        };
    }
    if (!eval { require Time::HiRes; 1 }) {
        $INC{'Time/HiRes.pm'} = __FILE__;
        eval q{
            package Time::HiRes;
            use base 'Exporter';
            our @EXPORT_OK = qw(gettimeofday tv_interval time);
            sub gettimeofday { return (CORE::time(), 0); }
            sub tv_interval  { return 0; }
            sub time         { return CORE::time(); }
            1;
        };
    }

    package Slim::Plugin::Base;
    sub initPlugin {}

    package Slim::Networking::SimpleAsyncHTTP;
    sub new {
        my ($class, $cb, $ecb, $opts) = @_;
        return bless { cb => $cb, ecb => $ecb, opts => $opts }, $class;
    }
    sub post {
        my ($self, $url, @rest) = @_;
        my $body = $rest[-1];
        $main::LAST_HTTP_POST = { url => $url, body => $body };
        if (defined $main::NEXT_HTTP_ERROR) {
            my $err = $main::NEXT_HTTP_ERROR;
            undef $main::NEXT_HTTP_ERROR;
            $self->{ecb}->($self, $err);
            return;
        }
        my $resp = bless { content => $main::NEXT_HTTP_BODY }, 'MockHttpResp';
        $self->{cb}->($resp);
    }
    sub get {
        my ($self, $url) = @_;
        if (defined $main::NEXT_HTTP_ERROR) {
            my $err = $main::NEXT_HTTP_ERROR;
            undef $main::NEXT_HTTP_ERROR;
            $self->{ecb}->($self, $err);
            return;
        }
        my $resp = bless { content => $main::NEXT_HTTP_BODY }, 'MockHttpResp';
        $self->{cb}->($resp);
    }

    package MockHttpResp;
    sub content { return $_[0]->{content}; }

    package Slim::Player::Playlist;
    sub track    { return $main::CURRENT_TRACK; }
    sub song     { return $main::CURRENT_SONG; }
    sub playList { return \@main::PLAYLIST_ITEMS; }

    package Slim::Player::Client;
    sub clients { return @main::CLIENTS; }

    package Slim::Schema;
    sub objectForUrl {
        my ($class, $args) = @_;
        return $main::TRACKS_BY_URL{$args->{url}};
    }
    sub find {
        my ($class, $entity, $id) = @_;
        return $main::TRACKS_BY_ID{$id} if ($entity || '') eq 'Track';
        return undef;
    }
    sub dbh { return undef; }

    package Slim::Utils::Cache;
    sub new { return bless { store => {} }, $_[0]; }
    sub get { return $_[0]->{store}{$_[1]}; }
    sub set { $_[0]->{store}{$_[1]} = $_[2]; }

    package Slim::Utils::Log;
    my $logger = MockLogger->new;
    sub addLogCategory { return $logger; }
    sub logger         { return $logger; }

    package Slim::Utils::Misc;
    sub getMediaDirs { return ['/music']; }
    sub pathFromFileURL {
        my $u = shift;
        $u =~ s{^file://}{};
        return $u;
    }
    sub fileURLFromPath {
        my $p = shift;
        return 'file://' . $p;
    }

    package Slim::Utils::Prefs;
    use base 'Exporter';
    our @EXPORT = qw(preferences);
    sub preferences { return MockPrefsObj->new(shift); }
    sub dir { return '/tmp'; }

    package Slim::Utils::Strings;
    sub setString {}
    sub string { return $_[0]; }

    package Slim::Utils::Timers;
    sub setTimer {
        my ($obj, $when, $sub) = @_;
        push @main::TIMERS, { obj => $obj, when => $when, sub => $sub };
    }
    sub killTimers {
        my ($obj, $sub) = @_;
        @main::TIMERS = grep { !($_->{obj} == $obj && $_->{sub} == $sub) } @main::TIMERS;
    }

    package Slim::Utils::PluginManager;
    our %ENABLED = (
        'Slim::Plugin::DontStopTheMusic::Plugin' => 1,
        'Plugins::BlissMixer::Plugin'            => 1,
    );
    sub isEnabled { return $ENABLED{$_[1]} ? 1 : 0; }

    package Slim::Plugin::DontStopTheMusic::Plugin;
    sub registerHandler {
        my ($class, $token, $code) = @_;
        push @main::REGISTERED_HANDLERS, $token;
    }
    sub unregisterHandler {}
    sub getMixableProperties { return \@main::MIXABLE_PROPS; }

    package JSON::XS::VersionOneAndTwo;
    use base 'Exporter';
    our @EXPORT = qw(to_json from_json);
    sub to_json {
        my $val = shift;
        return 'null' unless defined $val;
        if (!ref $val) {
            return $val if $val =~ /^-?(?:0|[1-9]\d*)(?:\.\d+)?$/;
            return '"' . $val . '"';
        }
        if (ref $val eq 'ARRAY') {
            return '[' . join(',', map { to_json($_) } @$val) . ']';
        }
        return '{' . join(',', map { '"' . $_ . '":' . to_json($val->{$_}) } sort keys %$val) . '}';
    }
    sub from_json { return []; }

    package URI::Escape;
    use base 'Exporter';
    our @EXPORT_OK = qw(uri_escape uri_escape_utf8 uri_unescape);
    sub uri_escape {
        my $s = shift // '';
        $s =~ s/([^A-Za-z0-9\-_.~])/sprintf('%%%02X', ord($1))/eg;
        return $s;
    }
    sub uri_escape_utf8 { return uri_escape(@_); }
    sub uri_unescape {
        my $s = shift // '';
        $s =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/eg;
        return $s;
    }
}

require OmniFlow::Plugin;
my $pkg = 'Plugins::OmniFlow::Plugin';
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

# 4. debugLogging updates LMS logger level
$main::PREFS{debugLogging} = 1;
Plugins::OmniFlow::Plugin::_applyLogLevel();
is($main::LAST_LOG_LEVEL, 'DEBUG', 'applyLogLevel enables DEBUG when debugLogging is on');
$main::PREFS{debugLogging} = 0;
Plugins::OmniFlow::Plugin::_applyLogLevel();
is($main::LAST_LOG_LEVEL, 'INFO', 'applyLogLevel resets to INFO when debugLogging is off');

# 5. Reconcile client pointing to deleted profile
@main::CLIENTS = ($client);
$main::CLIENT_PREFS{'aa:bb:cc:dd:ee:01'}{provider} = 'PLUGIN_OMNIFLOW_PROFILE_DELETED';
Plugins::OmniFlow::Plugin::_reconcileClientProfiles();
is($main::CLIENT_PREFS{'aa:bb:cc:dd:ee:01'}{provider}, $base_token, 'reconcileClientProfiles resets deleted profile token');

# 6. dontStopTheMusic always calls cb even if an exception occurs internally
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

print "1..$tests\n";
exit($failures ? 1 : 0);
