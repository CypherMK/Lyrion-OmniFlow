package OmniFlow::TestMocks;
use strict;
use warnings;
use File::Basename qw(dirname);
use Cwd qw(abs_path);

# Locate repo root from t/lib/OmniFlow/TestMocks.pm
my $root = abs_path(dirname(__FILE__) . '/../../..');
unshift @INC, $root unless grep { $_ eq $root } @INC;

our $MOCK_WEBUI = 0;
{
    package main;
    sub WEBUI { return $OmniFlow::TestMocks::MOCK_WEBUI ? 1 : 0; }
}

our %PREFS;
our %CLIENT_PREFS;
our @CLIENTS;
our %TRACKS_BY_URL;
our %TRACKS_BY_ID;
our @PLAYLIST_ITEMS;
our $MOCK_SHUFFLE_MODE = 0;
our $CURRENT_TRACK;
our $CURRENT_SONG;
our @MIXABLE_PROPS;
our $LAST_LOG_LEVEL = '';
our $LAST_CATEGORY_LOG_LEVEL = '';
our $LAST_CATEGORY_NAME = '';
our @LOG_MESSAGES;
our $LAST_HTTP_POST;
our $LAST_HTTP_GET_URL;
our $NEXT_HTTP_ERROR;
our $NEXT_HTTP_BODY = '';
our @REGISTERED_HANDLERS;
our @TIMERS;
our %MOCK_LIBRARY_TRACKS;
our %MOCK_CLIENT_LIBS;
our %MOCK_PERSISTENT;
our %MOCK_ALBUM_ARTIST_ROLE5;
our $USE_MOCK_DBH = 0;
our @EXECUTED_COMMANDS;
our @PROTECTED_URIS;
our @PROTECTED_COMMANDS;
our %REGISTERED_PAGES;
our %PAGE_LINKS;
our @SHOW_BRIEFLY;
our @DISPATCH_RULES;
our @JIVE_MENUS;
our %TRACKINFO_PROVIDERS;

sub reset_state {
    %PREFS = ();
    %CLIENT_PREFS = ();
    @CLIENTS = ();
    %TRACKS_BY_URL = ();
    %TRACKS_BY_ID = ();
    @PLAYLIST_ITEMS = ();
    $MOCK_SHUFFLE_MODE = 0;
    $CURRENT_TRACK = undef;
    $CURRENT_SONG = undef;
    @MIXABLE_PROPS = ();
    $LAST_LOG_LEVEL = '';
    $LAST_CATEGORY_LOG_LEVEL = '';
    $LAST_CATEGORY_NAME = '';
    @LOG_MESSAGES = ();
    $LAST_HTTP_POST = undef;
    $LAST_HTTP_GET_URL = undef;
    $NEXT_HTTP_ERROR = undef;
    $NEXT_HTTP_BODY = '';
    @REGISTERED_HANDLERS = ();
    @TIMERS = ();
    %MOCK_LIBRARY_TRACKS = ();
    %MOCK_CLIENT_LIBS = ();
    %MOCK_PERSISTENT = ();
    %MOCK_ALBUM_ARTIST_ROLE5 = ();
    $USE_MOCK_DBH = 0;
    @EXECUTED_COMMANDS = ();
    @PROTECTED_URIS = ();
    @PROTECTED_COMMANDS = ();
    %REGISTERED_PAGES = ();
    %PAGE_LINKS = ();
    @SHOW_BRIEFLY = ();
    @DISPATCH_RULES = ();
    @JIVE_MENUS = ();
    %TRACKINFO_PROVIDERS = ();
}

# Sync main::* aliases so tests can read/write $main::* directly
{
    no strict 'refs';
    *main::PREFS = \%PREFS;
    *main::CLIENT_PREFS = \%CLIENT_PREFS;
    *main::CLIENTS = \@CLIENTS;
    *main::TRACKS_BY_URL = \%TRACKS_BY_URL;
    *main::TRACKS_BY_ID = \%TRACKS_BY_ID;
    *main::PLAYLIST_ITEMS = \@PLAYLIST_ITEMS;
    *main::MOCK_SHUFFLE_MODE = \$MOCK_SHUFFLE_MODE;
    *main::CURRENT_TRACK = \$CURRENT_TRACK;
    *main::CURRENT_SONG = \$CURRENT_SONG;
    *main::MIXABLE_PROPS = \@MIXABLE_PROPS;
    *main::LAST_LOG_LEVEL = \$LAST_LOG_LEVEL;
    *main::LAST_CATEGORY_LOG_LEVEL = \$LAST_CATEGORY_LOG_LEVEL;
    *main::LAST_CATEGORY_NAME = \$LAST_CATEGORY_NAME;
    *main::LOG_MESSAGES = \@LOG_MESSAGES;
    *main::LAST_HTTP_POST = \$LAST_HTTP_POST;
    *main::LAST_HTTP_GET_URL = \$LAST_HTTP_GET_URL;
    *main::NEXT_HTTP_ERROR = \$NEXT_HTTP_ERROR;
    *main::NEXT_HTTP_BODY = \$NEXT_HTTP_BODY;
    *main::REGISTERED_HANDLERS = \@REGISTERED_HANDLERS;
    *main::TIMERS = \@TIMERS;
    *main::MOCK_LIBRARY_TRACKS = \%MOCK_LIBRARY_TRACKS;
    *main::MOCK_CLIENT_LIBS = \%MOCK_CLIENT_LIBS;
    *main::MOCK_PERSISTENT = \%MOCK_PERSISTENT;
    *main::MOCK_ALBUM_ARTIST_ROLE5 = \%MOCK_ALBUM_ARTIST_ROLE5;
    *main::USE_MOCK_DBH = \$USE_MOCK_DBH;
    *main::EXECUTED_COMMANDS = \@EXECUTED_COMMANDS;
    *main::PROTECTED_URIS = \@PROTECTED_URIS;
    *main::PROTECTED_COMMANDS = \@PROTECTED_COMMANDS;
    *main::REGISTERED_PAGES = \%REGISTERED_PAGES;
    *main::PAGE_LINKS = \%PAGE_LINKS;
    *main::SHOW_BRIEFLY = \@SHOW_BRIEFLY;
    *main::DISPATCH_RULES = \@DISPATCH_RULES;
    *main::JIVE_MENUS = \@JIVE_MENUS;
    *main::TRACKINFO_PROVIDERS = \%TRACKINFO_PROVIDERS;
}

{
    package MockGenre;
    sub new  { my ($class, $name) = @_; return bless { name => $name }, $class; }
    sub name { return $_[0]->{name} || ''; }
}

{
    package MockGenreRS;
    use overload
        '0+'     => sub { scalar @{$_[0]->{items} || []} },
        'bool'   => sub { scalar(@{$_[0]->{items} || []}) > 0 },
        fallback => 1;
    sub new {
        my ($class, @items) = @_;
        return bless { items => \@items }, $class;
    }
    sub all {
        my ($self) = @_;
        return @{$self->{items} || []};
    }
    sub count {
        my ($self) = @_;
        return scalar @{$self->{items} || []};
    }
}

{
    package MockContributor;
    sub new  { my ($class, $name) = @_; return bless { name => $name }, $class; }
    sub name { return $_[0]->{name} || ''; }
}

{
    package MockAlbum;
    sub new         { my ($class, %args) = @_; return bless \%args, $class; }
    sub id          { return $_[0]->{id}; }
    sub title       { return $_[0]->{title} || ''; }
    sub compilation { return $_[0]->{compilation} ? 1 : 0; }
    sub contributor { return defined $_[0]->{albumArtist} ? MockContributor->new($_[0]->{albumArtist}) : undef; }
    sub tracks      { return $_[0]->{tracks}; }
}

{
    package MockPersistent;
    sub new        { my ($class, %args) = @_; return bless \%args, $class; }
    sub rating     { return $_[0]->{rating}; }
    sub lastplayed { return $_[0]->{lastPlayed}; }
}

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
    sub albumartist { return $_[0]->{albumArtist}; }
    sub disc       { return defined $_[0]->{disc} ? $_[0]->{disc} : 1; }
    sub tracknum   { return defined $_[0]->{tracknum} ? $_[0]->{tracknum} : 0; }
    sub secs       { return defined $_[0]->{secs} ? $_[0]->{secs} : 200; }
    sub year       { return $_[0]->{year}; }
    sub genre      { return defined $_[0]->{genre} ? MockGenre->new($_[0]->{genre}) : undef; }
    sub genres     {
        my @objs;
        if (ref($_[0]->{genres}) eq 'ARRAY') {
            @objs = map { MockGenre->new($_) } @{$_[0]->{genres}};
        }
        elsif (defined $_[0]->{genre}) {
            @objs = (MockGenre->new($_[0]->{genre}));
        }
        return MockGenreRS->new(@objs);
    }
    sub album      {
        return undef unless defined $_[0]->{album} || defined $_[0]->{compilation} || defined $_[0]->{albumId} || defined $_[0]->{albumArtist};
        return MockAlbum->new(
            id          => $_[0]->{albumId},
            title       => $_[0]->{album} || '',
            compilation => $_[0]->{compilation},
            albumArtist => $_[0]->{albumArtist},
            tracks      => $_[0]->{albumTracks},
        );
    }
    sub persistent {
        my $p = $main::MOCK_PERSISTENT{$_[0]->{url} || ''};
        return undef unless $p;
        return MockPersistent->new(%$p);
    }
}

{
    package MockClientPrefs;
    sub new { my ($class, $cid) = @_; return bless { cid => $cid }, $class; }
    sub get { my ($self, $k) = @_; return $main::CLIENT_PREFS{$self->{cid}}{$k}; }
    sub set { my ($self, $k, $v) = @_; $main::CLIENT_PREFS{$self->{cid}}{$k} = $v; }
}

{
    package MockClient;
    sub new {
        my ($class, $id, $name) = @_;
        return bless { id => $id, name => ($name || $id) }, $class;
    }
    sub id          { return $_[0]->{id}; }
    sub name        { return $_[0]->{name}; }
    sub master      { return $_[0]; }
    sub showBriefly {
        my ($self, $msg, $dur) = @_;
        push @main::SHOW_BRIEFLY, { clientId => $self->{id}, msg => $msg, dur => $dur };
    }
    sub execute {
        my ($self, $cmd) = @_;
        push @main::EXECUTED_COMMANDS, { clientId => $self->{id}, cmd => $cmd };
        if ($main::SYNC_PLAYLIST_ON_EXECUTE && ref $cmd eq 'ARRAY' && ($cmd->[0] || '') eq 'playlist') {
            my $subcmd = $cmd->[1] || '';
            if ($subcmd eq 'clear') {
                @main::PLAYLIST_ITEMS = ();
                $main::CURRENT_SONG = undef;
            }
            elsif ($subcmd eq 'play' && defined $cmd->[2]) {
                my $tr = $main::TRACKS_BY_URL{$cmd->[2]} || MockTrack->new(id => 9998, url => $cmd->[2], title => $cmd->[2]);
                @main::PLAYLIST_ITEMS = ($tr);
                $main::CURRENT_SONG = $tr;
            }
            elsif ($subcmd eq 'add' && defined $cmd->[2]) {
                my $tr = $main::TRACKS_BY_URL{$cmd->[2]} || MockTrack->new(id => 9999, url => $cmd->[2], title => $cmd->[2]);
                push @main::PLAYLIST_ITEMS, $tr;
            }
            elsif ($subcmd eq 'move' && defined $cmd->[2] && defined $cmd->[3]) {
                my ($from, $to) = (int($cmd->[2]), int($cmd->[3]));
                if ($from >= 0 && $from <= $#main::PLAYLIST_ITEMS && $to >= 0 && $to <= $#main::PLAYLIST_ITEMS) {
                    my ($item) = splice @main::PLAYLIST_ITEMS, $from, 1;
                    splice @main::PLAYLIST_ITEMS, $to, 0, $item;
                }
            }
            elsif ($subcmd eq 'delete' && defined $cmd->[2]) {
                my $idx = int($cmd->[2]);
                splice @main::PLAYLIST_ITEMS, $idx, 1 if $idx >= 0 && $idx <= $#main::PLAYLIST_ITEMS;
            }
            elsif ($subcmd eq 'index' && defined $cmd->[2]) {
                my $idx = int($cmd->[2]);
                $main::CURRENT_SONG = $main::PLAYLIST_ITEMS[$idx] if $idx >= 0 && $idx <= $#main::PLAYLIST_ITEMS;
            }
        }
        return 1;
    }
}

{
    package MockHttpReq;
    sub new    { my ($class, $method) = @_; return bless { method => $method }, $class; }
    sub method { return $_[0]->{method}; }
}

{
    package MockHttpConn;
    sub new     { my ($class, $method) = @_; return bless { req => MockHttpReq->new($method) }, $class; }
    sub request { return $_[0]->{req}; }
}

{
    package MockWebResponse;
    sub new          { my ($c, %a) = @_; return bless { code => 200, headers => {}, request => $a{request} }, $c; }
    sub request      { return $_[0]->{request}; }
    sub code         { my ($s, $c) = @_; $s->{code} = $c if defined $c; return $s->{code}; }
    sub content_type { my ($s, $c) = @_; $s->{content_type} = $c if defined $c; return $s->{content_type}; }
    sub header       { my ($s, $k, $v) = @_; $s->{headers}{$k} = $v if defined $v; return $s->{headers}{$k}; }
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
    sub info  { push @main::LOG_MESSAGES, [ 'INFO',  $_[1] // '' ]; }
    sub warn  { push @main::LOG_MESSAGES, [ 'WARN',  $_[1] // '' ]; }
    sub error { push @main::LOG_MESSAGES, [ 'ERROR', $_[1] // '' ]; }
    sub debug { push @main::LOG_MESSAGES, [ 'DEBUG', $_[1] // '' ]; }
    sub is_debug { return $main::LAST_LOG_LEVEL eq 'DEBUG' ? 1 : 0; }
    sub level {
        my ($self, $lvl) = @_;
        $main::LAST_LOG_LEVEL = $lvl if defined $lvl;
        return $main::LAST_LOG_LEVEL;
    }
}

{
    package MockSth;
    sub new { my ($class, $sql) = @_; return bless { sql => $sql, rows => [], idx => 0 }, $class; }
    sub execute {
        my ($self, @params) = @_;
        $self->{rows} = [];
        $self->{idx} = 0;
        if ($self->{sql} =~ /SELECT\s+COUNT\(\*\)\s+FROM\s+library_track/i) {
            my $lib = shift @params;
            my $set = $main::MOCK_LIBRARY_TRACKS{$lib} || {};
            push @{$self->{rows}}, [ scalar keys %$set ];
        }
        elsif ($self->{sql} =~ /FROM\s+library_track/i) {
            my $lib = shift @params;
            my $set = $main::MOCK_LIBRARY_TRACKS{$lib} || {};
            for my $tid (@params) {
                push @{$self->{rows}}, [$tid] if $set->{$tid};
            }
        }
        elsif ($self->{sql} =~ /FROM\s+tracks_persistent\s+tp\s+JOIN\s+tracks/i && $self->{sql} =~ /playCount/i) {
            my @cands;
            my $lib = ($self->{sql} =~ /JOIN\s+library_track/i) ? shift @params : '';
            my $limit = shift(@params) || 40;
            my $libSet = $lib ? ($main::MOCK_LIBRARY_TRACKS{$lib} || {}) : undef;
            for my $u (keys %main::MOCK_PERSISTENT) {
                my $m = $main::MOCK_PERSISTENT{$u} || {};
                my $pc = $m->{playCount} || 0;
                next unless $pc > 0;
                my $tr = $main::TRACKS_BY_URL{$u};
                next unless $tr;
                next if $libSet && !$libSet->{$tr->id};
                push @cands, [ $pc, $u ];
            }
            @cands = sort { $b->[0] <=> $a->[0] } @cands;
            for my $c (@cands) {
                last if @{$self->{rows}} >= $limit;
                push @{$self->{rows}}, [$c->[1]];
            }
        }
        elsif ($self->{sql} =~ /FROM\s+tracks\s+t\s+LEFT\s+JOIN\s+contributors/i) {
            my $wantArtist = ($self->{sql} =~ /LOWER\(COALESCE\(c\.name/i) ? shift @params : '';
            my $wantTitle  = ($self->{sql} =~ /LOWER\(COALESCE\(t\.title/i) ? shift @params : '';
            for my $v ($wantArtist, $wantTitle) {
                if (defined $v) {
                    $v =~ s/^%|%$//g;
                    $v =~ s/\\([\\%_])/$1/g;
                }
            }
            for my $u (keys %main::TRACKS_BY_URL) {
                my $tr = $main::TRACKS_BY_URL{$u};
                next unless $tr;
                my $a = lc($tr->artistName || '');
                my $t = lc($tr->title || '');
                next if length($wantArtist || '') && index($a, lc($wantArtist)) == -1;
                next if length($wantTitle || '')  && index($t, lc($wantTitle)) == -1;
                my $pc = ($main::MOCK_PERSISTENT{$u} || {})->{playCount} || 0;
                push @{$self->{rows}}, [ $u, ($tr->title || ''), ($tr->artistName || ''), $pc ];
            }
        }
        return 1;
    }
    sub fetchrow_array {
        my $self = shift;
        return () if $self->{idx} >= @{$self->{rows}};
        return @{$self->{rows}[$self->{idx}++]};
    }
    sub finish {}
}

{
    package MockDbh;
    sub new { return bless {}, $_[0]; }
    sub prepare { my ($self, $sql) = @_; return MockSth->new($sql); }
    sub selectall_arrayref {
        my ($self, $sql, $attr, @params) = @_;
        my @out;
        if ($sql =~ /JOIN\s+tracks/i) {
            my $cutoff = $params[0] || 0;
            for my $url (keys %main::MOCK_PERSISTENT) {
                my $m = $main::MOCK_PERSISTENT{$url};
                next unless $m && defined $m->{lastPlayed} && $m->{lastPlayed} >= $cutoff;
                my $t = $main::TRACKS_BY_URL{$url};
                next unless $t;
                push @out, [ $t->title, $t->artistName, $m->{lastPlayed} ];
            }
        }
        elsif ($sql =~ /WHERE\s+lastPlayed\s*>=/i) {
            my $cutoff = $params[0] || 0;
            for my $url (keys %main::MOCK_PERSISTENT) {
                my $m = $main::MOCK_PERSISTENT{$url};
                if ($m && defined $m->{lastPlayed} && $m->{lastPlayed} >= $cutoff) {
                    push @out, [ $url, $m->{lastPlayed} ];
                }
            }
        }
        elsif ($sql =~ /FROM\s+tracks_persistent/i) {
            for my $url (@params) {
                my $m = $main::MOCK_PERSISTENT{$url};
                push @out, [ $url, $m->{rating}, $m->{lastPlayed} ] if $m;
            }
        }
        return \@out;
    }
    sub selectrow_array {
        my ($self, $sql, $attr, @params) = @_;
        if ($sql =~ /FROM\s+contributor_album/i && defined $params[0]) {
            my $name = $main::MOCK_ALBUM_ARTIST_ROLE5{$params[0]};
            return defined $name ? ($name) : ();
        }
        return ();
    }
}

BEGIN {
    $INC{'Slim/Plugin/Base.pm'} = __FILE__;
    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = __FILE__;
    $INC{'Slim/Player/Playlist.pm'} = __FILE__;
    $INC{'Slim/Player/Client.pm'} = __FILE__;
    $INC{'Slim/Music/VirtualLibraries.pm'} = __FILE__;
    $INC{'Slim/Web/Pages.pm'} = __FILE__;
    $INC{'Slim/Web/Settings.pm'} = __FILE__;
    $INC{'Slim/Web/HTTP/CSRF.pm'} = __FILE__;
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
        eval 'package Encode; use constant FB_CROAK => 1; sub decode { $_[1] } sub encode { $_[1] } sub encode_utf8 { my $s = $_[0]; utf8::encode($s) if defined $s; return $s; } 1;';
    }
    if (!eval { require Scalar::Util; 1 }) {
        $INC{'Scalar/Util.pm'} = __FILE__;
        eval q{
            package Scalar::Util;
            use base 'Exporter';
            our @EXPORT_OK = qw(blessed refaddr weaken);
            sub blessed {
                my $r = ref($_[0]);
                return undef unless $r;
                return undef if $r =~ /^(?:SCALAR|ARRAY|HASH|CODE|REF|GLOB|LVALUE|FORMAT|IO|VSTRING|Regexp)$/;
                return $r;
            }
            sub refaddr {
                my $r = $_[0];
                return undef unless ref($r);
                return ("$r" =~ /\(0x([0-9a-fA-F]+)\)/) ? hex($1) : 0;
            }
            sub weaken { 1 }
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
        $main::LAST_HTTP_GET_URL = $url;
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
    sub shuffle  { return $main::MOCK_SHUFFLE_MODE || 0; }

    package Slim::Player::Client;
    sub clients { return @main::CLIENTS; }
    sub getClient {
        my ($class_or_id, $maybe_id) = @_;
        my $id = defined $maybe_id ? $maybe_id : $class_or_id;
        for my $c (@main::CLIENTS) {
            return $c if $c && $c->id eq ($id // '');
        }
        return undef;
    }

    package Slim::Music::VirtualLibraries;
    sub getLibraries { return {}; }
    sub getLibraryIdForClient {
        my ($class, $client) = @_;
        return ($client && $client->can('id')) ? ($main::MOCK_CLIENT_LIBS{$client->id} || '') : '';
    }
    sub getTrackCount {
        my ($class, $libId) = @_;
        my $set = $main::MOCK_LIBRARY_TRACKS{$libId} || {};
        return scalar keys %$set;
    }

    package Slim::Web::Pages;
    sub addPageFunction {
        my ($class, $rx, $fn) = @_;
        $main::REGISTERED_PAGES{"$rx"} = $fn;
    }
    sub addPageLinks {
        my ($class, $menu, $href) = @_;
        $main::PAGE_LINKS{$menu} = { %{$main::PAGE_LINKS{$menu} || {}}, %{$href || {}} };
    }

    package Slim::Control::Request;
    sub addDispatch {
        my ($spec, $info) = @_;
        push @main::DISPATCH_RULES, { spec => $spec, info => $info };
    }

    package Slim::Control::Jive;
    sub registerPluginMenu {
        my ($menu, $node) = @_;
        push @main::JIVE_MENUS, { node => $node, menu => $menu };
    }

    package Slim::Menu::TrackInfo;
    sub registerInfoProvider {
        my ($class, $name, %args) = @_;
        $main::TRACKINFO_PROVIDERS{$name} = \%args;
    }

    package Slim::Web::Settings;
    sub new { return bless {}, $_[0]; }
    sub handler { return $_[2]; }

    package Slim::Web::HTTP::CSRF;
    sub protectName    { return $_[1]; }
    sub protectURI     { my ($c, $u) = @_; push @main::PROTECTED_URIS, $u; return $u; }
    sub protectCommand { my ($c, $cmd) = @_; push @main::PROTECTED_COMMANDS, (ref $cmd eq 'ARRAY' ? @$cmd : $cmd); return $cmd; }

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
    sub dbh {
        return MockDbh->new if $main::USE_MOCK_DBH;
        return undef;
    }

    package Slim::Utils::Cache;
    our %STORES;
    sub new {
        my ($class, $ns) = @_;
        $ns ||= 'default';
        $STORES{$ns} ||= {};
        return bless { store => $STORES{$ns} }, $class;
    }
    sub get {
        die "Wide character in subroutine entry\n"
            if defined $_[1] && $_[1] =~ /[^\x00-\xFF]/;
        return $_[0]->{store}{$_[1]};
    }
    sub set {
        die "Wide character in subroutine entry\n"
            if defined $_[1] && $_[1] =~ /[^\x00-\xFF]/;
        $_[0]->{store}{$_[1]} = $_[2];
    }

    package Slim::Utils::Log;
    my $logger = MockLogger->new;
    sub addLogCategory         { return $logger; }
    sub logger                 { return $logger; }
    sub setLogLevelForCategory {
        my ($class, $cat, $lvl) = @_;
        $main::LAST_CATEGORY_NAME = $cat;
        $main::LAST_CATEGORY_LOG_LEVEL = $lvl;
    }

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
        @main::TIMERS = grep {
            my $sameObj = (defined $_->{obj} && defined $obj) ? ($_->{obj} == $obj) : (!defined $_->{obj} && !defined $obj);
            my $sameSub = (defined $_->{sub} && defined $sub) ? ($_->{sub} == $sub) : (!defined $_->{sub} && !defined $sub);
            !($sameObj && $sameSub);
        } @main::TIMERS;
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
            my $s = "$val";
            $s =~ s/\\/\\\\/g;
            $s =~ s/"/\\"/g;
            $s =~ s/\n/\\n/g;
            $s =~ s/\r/\\r/g;
            $s =~ s/\t/\\t/g;
            return '"' . $s . '"';
        }
        if (ref $val eq 'ARRAY') {
            return '[' . join(',', map { to_json($_) } @$val) . ']';
        }
        return '{' . join(',', map { '"' . $_ . '":' . to_json($val->{$_}) } sort keys %$val) . '}';
    }
    sub from_json {
        my $raw = shift;
        if (eval { require JSON::PP; 1 }) {
            return JSON::PP::decode_json($raw);
        }
        # Only for running raw "perl t/*.t" in minimal perl-base containers without prove/perl-modules (JSON::PP).
        # GitHub CI (ubuntu-latest) and LMS provide core JSON::PP or JSON::XS.
        die "invalid json" unless defined $raw;
        my $pos = 0;
        my $len = length($raw);
        my $skip_ws = sub {
            while ($pos < $len && substr($raw, $pos, 1) =~ /\s/) { $pos++; }
        };
        my $parse_str = sub {
            die "expected string" unless substr($raw, $pos, 1) eq '"';
            $pos++;
            my $out = '';
            while ($pos < $len) {
                my $ch = substr($raw, $pos++, 1);
                return $out if $ch eq '"';
                if ($ch eq '\\') {
                    die "dangling escape" if $pos >= $len;
                    my $esc = substr($raw, $pos++, 1);
                    if    ($esc eq '"' || $esc eq '\\' || $esc eq '/') { $out .= $esc; }
                    elsif ($esc eq 'n') { $out .= "\n"; }
                    elsif ($esc eq 'r') { $out .= "\r"; }
                    elsif ($esc eq 't') { $out .= "\t"; }
                    elsif ($esc eq 'b') { $out .= chr(8); }
                    elsif ($esc eq 'f') { $out .= "\f"; }
                    elsif ($esc eq 'u') {
                        my $hex = substr($raw, $pos, 4);
                        die "bad unicode" unless $hex =~ /^[0-9A-Fa-f]{4}$/;
                        $pos += 4;
                        $out .= chr(hex($hex));
                    }
                    else { die "bad escape"; }
                }
                else {
                    $out .= $ch;
                }
            }
            die "unterminated string";
        };
        my $parse_val;
        $parse_val = sub {
            $skip_ws->();
            die "unexpected eof" if $pos >= $len;
            my $ch = substr($raw, $pos, 1);
            if ($ch eq '"') {
                return $parse_str->();
            }
            if ($ch eq '{') {
                $pos++;
                my %obj;
                $skip_ws->();
                if ($pos < $len && substr($raw, $pos, 1) eq '}') { $pos++; return \%obj; }
                while (1) {
                    $skip_ws->();
                    my $k = $parse_str->();
                    $skip_ws->();
                    die "expected :" unless $pos < $len && substr($raw, $pos++, 1) eq ':';
                    $obj{$k} = $parse_val->();
                    $skip_ws->();
                    die "unexpected eof" if $pos >= $len;
                    my $sep = substr($raw, $pos++, 1);
                    last if $sep eq '}';
                    die "expected ," unless $sep eq ',';
                }
                return \%obj;
            }
            if ($ch eq '[') {
                $pos++;
                my @arr;
                $skip_ws->();
                if ($pos < $len && substr($raw, $pos, 1) eq ']') { $pos++; return \@arr; }
                while (1) {
                    push @arr, $parse_val->();
                    $skip_ws->();
                    die "unexpected eof" if $pos >= $len;
                    my $sep = substr($raw, $pos++, 1);
                    last if $sep eq ']';
                    die "expected ," unless $sep eq ',';
                }
                return \@arr;
            }
            if (substr($raw, $pos) =~ /^\G(-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)/) {
                $pos += length($1);
                return 0 + $1;
            }
            if (substr($raw, $pos, 4) eq 'true')  { $pos += 4; return 1; }
            if (substr($raw, $pos, 5) eq 'false') { $pos += 5; return 0; }
            if (substr($raw, $pos, 4) eq 'null')  { $pos += 4; return undef; }
            die "invalid token at $pos";
        };
        my $val = $parse_val->();
        $skip_ws->();
        die "trailing content" if $pos < $len;
        return $val;
    }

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

require "OmniFlow/Settings.pm";
require "OmniFlow/GeneralSettings.pm";
$INC{"Plugins/OmniFlow/Settings.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/GeneralSettings.pm"} = __FILE__;
$INC{"Slim/Control/Request.pm"} = __FILE__;
$INC{"Slim/Control/Jive.pm"} = __FILE__;
$INC{"Slim/Menu/TrackInfo.pm"} = __FILE__;
require "OmniFlow/MixSource/Bliss.pm";
require "OmniFlow/MixSource/MusicIP.pm";
require "OmniFlow/MixSource/AudioMuse.pm";
require "OmniFlow/Exploration.pm";
require "OmniFlow/Filters.pm";
require "OmniFlow/Bias.pm";
require "OmniFlow/Albums.pm";
require "OmniFlow/ExternalData.pm";
require "OmniFlow/Backup.pm";
require "OmniFlow/EzMode.pm";
require "OmniFlow/HitsMix.pm";
$INC{"Plugins/OmniFlow/MixSource/Bliss.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/MixSource/MusicIP.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/MixSource/AudioMuse.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/Exploration.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/Filters.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/Bias.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/Albums.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/ExternalData.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/Backup.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/EzMode.pm"} = __FILE__;
$INC{"Plugins/OmniFlow/HitsMix.pm"} = __FILE__;
require OmniFlow::Plugin;

1;
