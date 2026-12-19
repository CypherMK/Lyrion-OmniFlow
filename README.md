# OmniFlow

A Lyrion Music Server (LMS) plugin providing a **Don't Stop The Music (DSTM)** provider.
It uses acoustic **MusicIP** mix logic and filters candidates using a **configurable minimum track rating** (0-100, 0 = no minimum), exclusion lists, cooldowns, and track duration limits.

## Key Features

- Registers directly with LMS via `Slim::Plugin::DontStopTheMusic::Plugin->registerHandler`
- Uses non-blocking HTTP requests (`Slim::Networking::SimpleAsyncHTTP`) to MusicIP (`/api/mix`)
- Checks every candidate against `tracks_persistent.rating >= 60` (with optional RatingsLight / TrackStat fallback)
- Strictly excludes unrated tracks.
- Track repeat guard: minimum 7 day(s) via tracks_persistent.lastPlayed
- Exclusion rules for genres, artists, folders/path patterns, keywords, and compilation albums (`_isExcludedTrack`)
- Track duration filter: 90s - 720s (`$track->secs`)
- Cooldowns for artist (6), album (4), and track (20)
- Optional taste profile weighting: disabled
- Path mapping between MusicIP (`/mnt/music`) and LMS (`/music`)
- Retries with additional recent seeds / wider variety (retry_next_seed) without ever queuing lower-rated tracks
- Localized LMS settings strings in EN (default), NL, DE, FR, ES, and IT

## Installation in Lyrion Music Server

1. Extract the ZIP archive into your LMS `Plugins/` directory so `Plugins/OmniFlow/Plugin.pm` exists.
2. Restart Lyrion Music Server.
3. Under **Settings -> Advanced -> OmniFlow**, verify the MusicIP host (`127.0.0.1:10002`) and leave the path prefixes empty unless LMS and MusicIP use different root paths.
4. Enable the provider per player under **Settings -> Player -> Don't Stop The Music -> OmniFlow**.
