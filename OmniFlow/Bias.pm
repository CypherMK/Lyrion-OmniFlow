package Plugins::OmniFlow::Bias;

use strict;
use warnings;

my %clientRatingBias;

sub resetState {
    %clientRatingBias = ();
}

sub _counterKey {
    my ($clientId, $profileId) = @_;
    return '' unless defined $clientId && length $clientId;
    return (defined $profileId && length $profileId) ? "$clientId:$profileId" : $clientId;
}

sub resetClient {
    my ($clientId, $profileId) = @_;
    return unless defined $clientId && length $clientId;
    if (defined $profileId && length $profileId) {
        delete $clientRatingBias{"$clientId:$profileId"};
        return;
    }
    delete $clientRatingBias{$clientId};
    my $prefix = "$clientId:";
    for my $k (keys %clientRatingBias) {
        delete $clientRatingBias{$k} if index($k, $prefix) == 0;
    }
}

sub _getClientCounters {
    my ($clientId, $profileId) = @_;
    my $key = _counterKey($clientId, $profileId);
    return { ratedTotal => 0, ratedHigh => 0 } unless length $key;
    $clientRatingBias{$key} ||= { ratedTotal => 0, ratedHigh => 0 };
    return $clientRatingBias{$key};
}

sub _isRatingBiasActive {
    my ($profile) = @_;
    return 0 unless $profile && ref $profile eq 'HASH';
    my $pct    = defined $profile->{ratingBiasPct}    ? int($profile->{ratingBiasPct})    : 0;
    my $target = defined $profile->{ratingBiasTarget} ? int($profile->{ratingBiasTarget}) : 0;
    return ($pct > 0 && $target > 0) ? 1 : 0;
}

sub _isMetadataBiasActive {
    my ($profile) = @_;
    return 0 unless $profile && ref $profile eq 'HASH';
    my $lpMode  = $profile->{lastPlayedBiasMode} || 'off';
    my $lpStr   = defined $profile->{lastPlayedBiasStrength} ? int($profile->{lastPlayedBiasStrength}) : 0;
    my $pcMode  = $profile->{playCountBiasMode}  || 'off';
    my $pcStr   = defined $profile->{playCountBiasStrength}  ? int($profile->{playCountBiasStrength})  : 0;
    my $addMode = $profile->{addedBiasMode}      || 'off';
    my $addStr  = defined $profile->{addedBiasStrength}      ? int($profile->{addedBiasStrength})      : 0;
    return 1 if $lpMode  ne 'off' && $lpStr  > 0;
    return 1 if $pcMode  ne 'off' && $pcStr  > 0;
    return 1 if $addMode ne 'off' && $addStr > 0;
    return 0;
}

sub _isBiasActive {
    my ($profile) = @_;
    return (_isRatingBiasActive($profile) || _isMetadataBiasActive($profile)) ? 1 : 0;
}

sub _biasWindowSeconds {
    my ($profile) = @_;
    return 0 unless $profile && ref $profile eq 'HASH';
    my $val = defined $profile->{addedWindowValue} ? int($profile->{addedWindowValue}) : 0;
    return 0 if $val <= 0;
    my $unit = $profile->{addedWindowUnit} || 'years';
    if ($unit eq 'months') {
        return int($val * 30.4375 * 86400 + 0.5);
    }
    return int($val * 365.25 * 86400 + 0.5);
}

sub _computeLastPlayedSubScore {
    my ($lastPlayed, $mode, $now) = @_;
    return undef unless defined $mode && $mode ne 'off';
    if (!defined $lastPlayed || $lastPlayed <= 0) {
        return $mode eq 'least_recent' ? 100 : 0;
    }
    my $ageDays = ($now - $lastPlayed) / 86400;
    $ageDays = 0 if $ageDays < 0;
    my $norm = log(1 + $ageDays) / log(1 + 365);
    $norm = 1 if $norm > 1;
    $norm = 0 if $norm < 0;
    return $mode eq 'least_recent'
        ? int($norm * 100 + 0.5)
        : int((1 - $norm) * 100 + 0.5);
}

sub _computePlayCountSubScore {
    my ($playCount, $mode) = @_;
    return undef unless defined $mode && $mode ne 'off';
    my $cnt = (defined $playCount && $playCount > 0) ? $playCount : 0;
    my $norm = log(1 + $cnt) / log(1 + 50);
    $norm = 1 if $norm > 1;
    $norm = 0 if $norm < 0;
    return $mode eq 'higher'
        ? int($norm * 100 + 0.5)
        : int((1 - $norm) * 100 + 0.5);
}

sub _computeAddedSubScore {
    my ($added, $mode, $windowSec, $now) = @_;
    return undef unless defined $mode && $mode ne 'off';
    if (!defined $added || $added <= 0) {
        return 50;
    }
    my $ageSec = $now - $added;
    $ageSec = 0 if $ageSec < 0;
    if ($windowSec && $windowSec > 0) {
        if ($mode eq 'newer') {
            if ($ageSec <= $windowSec) {
                my $s = 100 - int(($ageSec / $windowSec) * 15 + 0.5);
                return $s < 85 ? 85 : ($s > 100 ? 100 : $s);
            }
            my $over = ($ageSec - $windowSec) / $windowSec;
            my $s = int(40 * exp(-$over) + 0.5);
            return $s < 0 ? 0 : ($s > 40 ? 40 : $s);
        }
        else {
            if ($ageSec >= $windowSec) {
                my $over = ($ageSec - $windowSec) / $windowSec;
                $over = 1 if $over > 1;
                my $s = 85 + int($over * 15 + 0.5);
                return $s > 100 ? 100 : ($s < 85 ? 85 : $s);
            }
            my $s = int(40 * ($ageSec / $windowSec) + 0.5);
            return $s < 0 ? 0 : ($s > 40 ? 40 : $s);
        }
    }
    my $ageDays = $ageSec / 86400;
    my $norm = log(1 + $ageDays) / log(1 + 3652.5);
    $norm = 1 if $norm > 1;
    $norm = 0 if $norm < 0;
    return $mode eq 'newer'
        ? int((1 - $norm) * 100 + 0.5)
        : int($norm * 100 + 0.5);
}

sub _computeTrackBiasScore {
    my ($meta, $profile, $now) = @_;
    $meta    ||= {};
    $profile ||= {};
    $now = time() unless defined $now && $now > 0;

    my $lpMode  = $profile->{lastPlayedBiasMode} || 'off';
    my $lpStr   = defined $profile->{lastPlayedBiasStrength} ? int($profile->{lastPlayedBiasStrength}) : 0;
    $lpStr = 0 if $lpStr < 0;
    $lpStr = 100 if $lpStr > 100;

    my $pcMode  = $profile->{playCountBiasMode} || 'off';
    my $pcStr   = defined $profile->{playCountBiasStrength} ? int($profile->{playCountBiasStrength}) : 0;
    $pcStr = 0 if $pcStr < 0;
    $pcStr = 100 if $pcStr > 100;

    my $addMode = $profile->{addedBiasMode} || 'off';
    my $addStr  = defined $profile->{addedBiasStrength} ? int($profile->{addedBiasStrength}) : 0;
    $addStr = 0 if $addStr < 0;
    $addStr = 100 if $addStr > 100;

    my $weightedSum = 0;
    my $totalStr    = 0;
    my ($lpScore, $pcScore, $addScore);

    if ($lpMode ne 'off' && $lpStr > 0) {
        $lpScore = _computeLastPlayedSubScore($meta->{lastPlayed}, $lpMode, $now);
        $weightedSum += $lpScore * $lpStr;
        $totalStr    += $lpStr;
    }

    if ($pcMode ne 'off' && $pcStr > 0) {
        $pcScore = _computePlayCountSubScore($meta->{playCount}, $pcMode);
        $weightedSum += $pcScore * $pcStr;
        $totalStr    += $pcStr;
    }

    if ($addMode ne 'off' && $addStr > 0) {
        my $winSec = _biasWindowSeconds($profile);
        $addScore = _computeAddedSubScore($meta->{added}, $addMode, $winSec, $now);
        $weightedSum += $addScore * $addStr;
        $totalStr    += $addStr;
    }

    if ($totalStr <= 0) {
        return {
            active      => 0,
            score       => 0,
            blendWeight => 0,
            lpScore     => undef,
            pcScore     => undef,
            addScore    => undef,
        };
    }

    my $score = int(($weightedSum / $totalStr) + 0.5);
    my $strengthNorm = $totalStr / 100;
    $strengthNorm = 1 if $strengthNorm > 1;
    # Keep at least 35% weight for acoustic/taste/popularity flow so bias stays a soft preference.
    my $blendWeight = $strengthNorm * 0.65;

    return {
        active      => 1,
        score       => $score,
        blendWeight => $blendWeight,
        lpScore     => $lpScore,
        pcScore     => $pcScore,
        addScore    => $addScore,
    };
}

sub _shouldPrioritizeRatingBias {
    my ($counters, $profile) = @_;
    return 0 unless _isRatingBiasActive($profile);
    my $pct    = int($profile->{ratingBiasPct} || 0);
    my $total  = ($counters && defined $counters->{ratedTotal}) ? int($counters->{ratedTotal}) : 0;
    my $high   = ($counters && defined $counters->{ratedHigh})  ? int($counters->{ratedHigh})  : 0;
    return 1 if $pct >= 100;
    return 1 if $total <= 0;
    my $share = ($high * 100) / $total;
    return ($share < $pct) ? 1 : 0;
}

sub _recordRatingBiasPick {
    my ($counters, $rating, $profile) = @_;
    return unless $counters && ref $counters eq 'HASH';
    return unless _isRatingBiasActive($profile);
    return unless defined $rating && $rating > 0;
    my $target = int($profile->{ratingBiasTarget} || 0);
    $counters->{ratedTotal} = ($counters->{ratedTotal} || 0) + 1;
    $counters->{ratedHigh}  = ($counters->{ratedHigh}  || 0) + 1 if $rating >= $target;
}

# Order candidates so the quota holds pick by pick, not once per batch.
sub _reorderByRatingBias {
    my ($listRef, $ratingByUrl, $targetRating, $counters, $pct) = @_;
    return unless $listRef && ref $listRef eq 'ARRAY' && @$listRef > 1;
    return unless defined $targetRating && $targetRating > 0;
    $pct = 100 unless defined $pct;
    my $total = ($counters && ref $counters eq 'HASH' && defined $counters->{ratedTotal}) ? int($counters->{ratedTotal}) : 0;
    my $high  = ($counters && ref $counters eq 'HASH' && defined $counters->{ratedHigh})  ? int($counters->{ratedHigh})  : 0;
    my $isHigh = sub {
        my $tr = $_[0];
        return 0 unless $tr;
        my $u = ($tr->can('url') && defined $tr->url) ? $tr->url : '';
        my $r = (length($u) && $ratingByUrl && exists $ratingByUrl->{$u}) ? $ratingByUrl->{$u} : undef;
        return (defined $r && $r >= $targetRating) ? 1 : 0;
    };
    my @rest = grep { $_ } @$listRef;
    my @out;
    while (@rest) {
        my $idx = 0;
        if ($pct >= 100 || !$total || ($high * 100) / $total < $pct) {
            for my $i (0 .. $#rest) {
                if ($isHigh->($rest[$i])) {
                    $idx = $i;
                    last;
                }
            }
        }
        my ($next) = splice(@rest, $idx, 1);
        $total++;
        $high++ if $isHigh->($next);
        push @out, $next;
    }
    @$listRef = @out;
}

1;
