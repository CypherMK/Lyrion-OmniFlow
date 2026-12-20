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
- **Library Views (Virtual Libraries)**: restrict DSTM mixes to the entire library, the player's active Library View (`Slim::Music::VirtualLibraries->getLibraryIdForClient`), or a fixed Library View ID via SQL lookup on `library_track`
- **Multiple Mix Profiles**: define multiple named profiles (default: Default Flow, Focus, Discovery); manage them from tabs at the top of the settings page with a `+` button to add a profile. Each profile registers its own DSTM provider entry so different players can use tailored mixes
- **Separate General Settings page**: MusicIP server host/port, HTTP timeout, rating source, path mapping, taste cache & accounts, and debug logging live on their own **General Settings** page under **Settings -> Advanced** (also linked directly from the Mix Profiles tab bar)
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
3. Under **Settings -> Advanced -> OmniFlow - General Settings**, verify the MusicIP host (`127.0.0.1:10002`) and leave the path prefixes empty unless LMS and MusicIP use different root paths.
4. Under **Settings -> Advanced -> OmniFlow**, switch between profile tabs (or click `+` to add one) to customize filters and Library Views per profile.
5. Enable the desired profile per player under **Settings -> Player -> Don't Stop The Music -> OmniFlow**.

## Automated Releases (GitHub Actions)

Pushing a version tag (e.g. `git tag v1.0.1 && git push origin v1.0.1`) triggers `.github/workflows/release.yml`, which validates versions in `OmniFlow/Plugin.pm` and `OmniFlow/install.xml`, builds `OmniFlow.v1.0.1.zip`, publishes the GitHub Release asset, and updates `repo.xml` with the new download URL and SHA-1 checksum.

### Development & AI Transparency
This plugin is developed with AI-assisted engineering for architectural consistency, robust Perl state-machine design, comprehensive unit testing, and documentation. All network protocols (HTTP XML/Direct and Telnet), volume sync routines, and safety guards are verified against real Marantz and Denon AVR hardware. Pull requests and feedback in the Lyrion community forum are always welcome! 
https://forums.lyrion.org/forum/user-forums/3rd-party-software/1847241-announce-omniflow-intelligent-dstm-mix-engine
