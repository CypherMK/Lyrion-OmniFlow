# OmniFlow

A Lyrion Music Server (LMS) plugin providing a **Don't Stop The Music (DSTM)** provider.
It supports both **MusicIP** and **Bliss Mixer** as acoustic mix sources and filters every candidate through the exact same **configurable minimum track rating** (0-100, 0 = no minimum), exclusion lists, cooldowns, Library Views, and track duration limits.

## Key Features

- Registers directly with LMS via `Slim::Plugin::DontStopTheMusic::Plugin->registerHandler`
- **Selectable Mix Source per profile**: choose between **MusicIP** (`GET /api/mix`) and **Bliss Mixer** (`POST /api/mix` with automatic fallback to `Plugins::BlissMixer::Plugin` over LMS CLI when running with an ephemeral port)
- Checks every candidate against `tracks_persistent.rating >= 60` (with optional RatingsLight / TrackStat fallback)
- Strictly excludes unrated tracks.
- Track repeat guard: minimum 7 day(s) via tracks_persistent.lastPlayed
- Exclusion rules for genres, artists, folders/path patterns, keywords, and compilation albums (`_isExcludedTrack`)
- Track duration filter: 90s - 720s (`$track->secs`)
- Cooldowns for artist (6), album (4), and track (20)
- Optional taste profile weighting: disabled — fetches up to **500** ListenBrainz artists (normalized keys, multi-profile cache warmup, in-flight deduplication) and logs a concise `Taste summary` with hit counts and elapsed time per mix
- **Global Hits Filter (Deezer / ListenBrainz / Last.fm)**: per-profile mode (`off`, `prefer`, or `only`) with `relaxed` / `normal` / `strict` thresholds and long local caching (default **30 days**). Combines free, keyless **Deezer** track popularity rank and **ListenBrainz** sitewide stats (plus optional Last.fm `artist.getTopTracks` when an API key is configured) so users with zero API keys and few local ratings can still play well-known hits without blocking DSTM (warms asynchronously and fails open while cache is cold)
- **Year & Decade Filter**: per-profile `From year` / `To year` range with quick decade buttons (`60s`-`20s`), missing-year handling, and configurable **Year source** (local LMS tag only, local tag with **MusicBrainz** fallback when missing, or MusicBrainz original first-release year first — keyless, sequential 1 req / 3.5s background queue with 503/429 backoff, original release-group matching, 90-day local cache)
- Fast candidate filtering: batches `tracks_persistent` `rating` and `lastPlayed` lookups into a single SQL query per response and builds the cooldown snapshot once per attempt
- **Library Views (Virtual Libraries)**: restrict DSTM mixes to the entire library, the player's active Library View (`Slim::Music::VirtualLibraries->getLibraryIdForClient`), or a fixed Library View ID via SQL lookup on `library_track`
- **Multiple Mix Profiles**: define multiple named profiles (default: Default Flow, Focus, Discovery); manage them from tabs at the top of the settings page with `+` to add and a quick Duplicate button. New profiles inherit global taste defaults and show an inline warning if required account details are missing
- **Test Profile tab (dry run + Play now)**: preview up to **50 tracks** (30-second time limit) for any profile with an optional seed artist/track (or a frequently played track when left empty), inspect a simple summarized skip report without modifying your active playlist, and start playing the preview playlist immediately on your chosen LMS player with **Play now**
- **Separate General Settings page**: MusicIP and Bliss Mixer server hosts/ports, HTTP timeout, rating source, path mapping, taste cache & accounts, and debug logging live on their own **General Settings** page under **Settings -> Advanced** (also linked directly from the Mix Profiles tab bar)
- Path mapping between MusicIP (`/mnt/music`) and LMS (`/music`)
- Retries with additional recent seeds / wider variety (retry_next_seed) without ever queuing lower-rated tracks
- Localized LMS settings strings in EN (default), NL, DE, FR, ES, and IT

## Installation in Lyrion Music Server

### Option 1: LMS Extension Repository (Recommended)
1. Open **Settings -> Manage Plugins** in Lyrion Music Server.
2. Add the repository URL under **Additional Repositories**:
   `https://raw.githubusercontent.com/CypherMK/Lyrion-OmniFlow/main/repo.xml`
3. Enable **OmniFlow** and restart LMS when prompted.

### Option 2: Manual ZIP Install
1. Download the latest `OmniFlow.v*.zip` from [GitHub Releases](https://github.com/CypherMK/Lyrion-OmniFlow/releases) and extract it into your LMS `Plugins/` directory so `Plugins/OmniFlow/Plugin.pm` exists.
2. Restart Lyrion Music Server.
3. Under **Settings -> Advanced -> OmniFlow - General Settings**, verify the MusicIP (`127.0.0.1:10002`) or Bliss Mixer (`127.0.0.1:12000`) server settings. Leave prefixes empty unless LMS and MusicIP use different root paths; Bliss Mixer resolves LMS media directories automatically and falls back to the installed LMS Bliss Mixer plugin if needed.
4. Under **Settings -> Advanced -> OmniFlow**, switch between profile tabs (or click `+` to add one) to choose MusicIP or Bliss Mixer and customize filters and Library Views per profile.
5. Enable the desired profile per player under **Settings -> Player -> Don't Stop The Music -> OmniFlow**.

## Automated Releases (GitHub Actions)

Pushing a version tag (e.g. `git tag v1.2.0 && git push origin v1.2.0`) triggers `.github/workflows/release.yml`, which validates versions in `OmniFlow/Plugin.pm` and `OmniFlow/install.xml`, builds `OmniFlow.v1.2.0.zip`, publishes the GitHub Release asset, and updates `repo.xml` with the new download URL and SHA-1 checksum.
