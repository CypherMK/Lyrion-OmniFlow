# OmniFlow

A Lyrion Music Server (LMS) plugin providing a **Don't Stop The Music (DSTM)** provider.
It supports both **MusicIP** and **Bliss Mixer** as acoustic mix sources and filters every candidate through the exact same **configurable minimum track rating** (0-100, 0 = no minimum), exclusion lists, cooldowns, Library Views, and track duration limits.

## Key Features

- Registers directly with LMS via `Slim::Plugin::DontStopTheMusic::Plugin->registerHandler`
- **Hits Mix & Artist Basket (v1.9.0)**: create a Hits Playlist-style mix directly from the currently playing artist or a **multi-artist basket** (works **without** a Last.fm API key via Deezer + ListenBrainz, and also supports Last.fm). Set `hitsSimilarCount` (`0-100`, default `12`, `0` = basket artists only; higher than 12 is fully supported), `hitsPlaylistLength` (`5-500`, default `40`), and `songVersionPreference` (*Greatest Hits/compilation*, *original studio album*, *highest rated*, or *earliest release* — also honored when `All versions as one song` is enabled in Track Mode). Shared similar artists across multiple basket seeds are automatically boosted. Available both as a **continuous DSTM mode** (`playbackMode = hits_mix`) and as a **one-shot playlist builder** in **Live DSTM** (`live.html`) and the LMS track menu (supporting both immediate playback and non-destructive queue appending). For one-shot playlists, unrated tracks from the selected and similar artists are admitted to fill the requested playlist length when rated tracks are scarce, unless unrated tracks are strictly set to `exclude`.
- **EZ Mode (v1.8.0)**: optional 7-step Popular <-> Adventurous slider (`1` Greatest Hits through `4` Balanced to `7` Deep Exploration). Uses at least `60` (3★) only on rated tracks and mixes unrated tracks by ratio (`1/10` to `1/2`, or `allow` at level 7) so libraries with few or no ratings keep playing. New profiles created with `+` start in EZ Mode; existing/upgraded/default profiles keep full manual control, and disabling EZ Mode automatically restores your previous manual settings (including rating floor, AudioMuse-AI engine, and CLAP prompt). AudioMuse-AI defaults to **MusiCNN** in EZ Mode, and EZ Mode can also be toggled and tuned directly from **Live DSTM** (`live.html` and Settings Live DSTM). Remember to pick your **Mix source** per profile and configure its server settings in **General Settings**.
- **Selectable Mix Source per profile**: choose between **MusicIP** (`GET /api/mix`), **Bliss Mixer** (`POST /api/mix` with automatic fallback to `Plugins::BlissMixer::Plugin` over LMS CLI when running with an ephemeral port), or **AudioMuse-AI** (MusiCNN, CLAP, Semantic Grove, Hyperbolic, Alchemy)
- Checks every candidate against the profile's configurable `minRating` threshold (`tracks_persistent.rating >= minRating`, Default Flow `60`, with optional RatingsLight / TrackStat fallback) and per-profile unrated policy (`exclude`, `ratio`, or `allow`)
- Default Flow unrated policy: Strictly excludes unrated tracks. (Discovery uses ratio mode by default; every Mix Profile configures its own threshold and unrated policy)
- Track repeat guard: minimum 7 day(s) via tracks_persistent.lastPlayed
- Exclusion rules for genres, artists, folders/path patterns, keywords (whole-word matching as of v1.6.0 so `live` no longer blocks *Alive*/*Deliver*; note that `remaster`, `demo`, or `instrumental` no longer match *Remastered*/*Demos*/*Instrumentals*), and compilation albums (`_isExcludedTrack`)
- Track duration filter: 90s - 720s (`$track->secs`)
- Cooldowns for artist (6), album (4), track (20), and genre (0)
- **Flow Exploration & Journey (v1.4.0)**: per-profile exploration controls that keep playlists moving across moods and genres while obeying all hard filters (rating, unrated, duration, year, hits, exclusions, Library View, song-version dedupe). Choose `off` (classic flow), **Gradual drift** (`driftStrength`), **Periodic seed jump** (`seedJumpInterval`), or **Genre journey** (`genreJourney` route such as `Rock|Indie, Pop, Dance|Electronic, Hip-Hop|Rap` with `genreJourneySteps` tracks per step). Supports built-in **genre families** (`genreFamilies`, word-boundary matching so `Hip-Hop` matches `Rap` without false positives), `|`/`/` grouped alternatives per step, automatic skipping of empty steps, and clickable **LMS library genre chips with track counts**. **Genre cooldown** pauses automatically when **Mix Genres** or **Genre journey** is active, and falls back smoothly if every candidate would be blocked.
- **Soft Mix Bias (v1.5.0 / Album Mode v1.6.4)**: per-profile soft preference steering in both Track Mode and Album Mode without shrinking your eligible pool: **high-rating quota** (`ratingBiasPct` / `ratingBiasTarget`, e.g. reserve 30% of slots for `80+` favorites while filling remaining slots normally), **last-played bias** (`least_recent` / `most_recent`, album newest play), **play-count bias** (`lower` / `higher`, album average), and **added-date bias** (`newer` / `older` with configurable months/years window, album median). All hard rules (rating floor, unrated policy, exclusions, Library View, cooldowns) remain enforced.
- **Album Mode & Album Highlights (v1.6.0 / v1.6.1)**: set `playbackMode = albums` per profile to queue complete albums instead of single tracks, or `album_highlights` (v1.6.1) to queue only the top `albumHighlightsCount` tracks (default 4, ranked by local rating, cached/background-fetched global popularity, taste profile, and mix votes) in `album_order` or `score` order. Automatically detects whether the queue ended on a single track (1 seed) or a full album (multi-seed spread evenly up to `albumMaxSeedTracks`, skipping `<60s` intros for both MusicIP and Bliss Mixer), then selects the best matching album using a **size-neutral match score** (coverage normalized by track count, multi-seed consensus, acoustic rank, genre match, optional taste profile weighting, and optional global popularity preference). In album modes, **Hits only** checks each album's strongest hit (failing open while cache warms, so an album's first uncached selection relies on acoustic/rating/taste while background Deezer/Last.fm lookups populate the cache for subsequent rounds—strictly bounded to the winning album and up to 2 runner-ups in Full Albums mode).
  - **Album rules & differences from Track Mode**: queues the full sorted album tracklist (or top highlights in `album_highlights`); enforces `albumMinTracks` / `albumMaxTracks` (default 3-25, pre-filtered via a single batched `COUNT(*)` SQL query so giant compilations never slow down selection), `excludeCompilations`, hard exclusions, effective year range (incl. MusicBrainz lookup), `artistCooldown` / `albumCooldown` across rounds, Library View rule (`all` tracks inside view or `any`), repeat-days margin (`albumRepeatMaxPct`, 0% = even 1 recently played track skips the album), and evaluates `minRating` against the **average rating of rated tracks only** (unrated tracks never pull the average down; `unratedMode = exclude` skips fully unrated albums while `ratio` admits them only on matching album rounds). Global Hits filter, Taste Profile, and Soft Mix Bias work across **Track Mode, Full Albums, and Album Highlights** (with bounded background popularity lookups and fail-open `Hits only` peak-hit filtering). Song-version dedupe, track cooldown, and min/max track duration apply to **Track Mode only**. If the acoustic mixer finds no eligible album, `albumFallbackMode` optionally searches local library albums via cached Last.fm / ListenBrainz similar artists and/or matching genres while honoring every active album filter.
- Optional taste profile weighting: disabled by default (when enabled, fetches up to **500** ListenBrainz artists with normalized keys, multi-profile cache warmup, in-flight deduplication, and logs a concise `Taste summary` with hit counts and elapsed time per mix)
- **Global Hits Filter (Deezer / ListenBrainz / Last.fm)**: per-profile mode (`off`, `prefer`, or `only`) with `relaxed` / `normal` / `strict` thresholds and long local caching (default **30 days**). Combines free, keyless **Deezer** track popularity rank and **ListenBrainz** sitewide stats (plus optional Last.fm `artist.getTopTracks` when an API key is configured) so users with zero API keys and few local ratings can still play well-known hits without blocking DSTM (warms asynchronously and fails open while cache is cold)
- **Track Artist Focus & Artist Highlights (v1.6.2)**:
  - **Artist Highlights (`playbackMode = artist_highlights`)**: picks a matching artist per round and queues that artist's Top-N tracks (`min(artistTopLimit, 15)`, either Top-N hits or Deep Cuts) together in the playlist while honoring all filters, ratings, exclusions, song-version dedupe, and `artistCooldown` across rounds.
  - **Track Mode Focus (`playbackMode = tracks`)**: per-profile filter for **Track Mode (including similar artists)** to focus exclusively on each artist's Top-N signature hits (`artist_hits`) or deep cuts outside their Top-N (`deep_cuts`), with a configurable threshold `artistTopLimit` (`1..100`, default `5`). In **Auto** mode, combines ListenBrainz Top Recordings (optional ListenBrainz User Token in General Settings recommended for cache-miss artists, otherwise automatically pauses anonymous 401 misses and relies on Deezer/Last.fm), Deezer Artist Top (up to 100 tracks), and Last.fm `artist.getTopTracks` using **weighted rank averaging** so Top-N stays strict, verifies artist homonyms (e.g. *Genesis*, *Muse*, *Sonia*, *Echo & the Bunnymen*) against local library track/album titles, and applies a safe fallback (unless `fallbackBehavior = stop_strict`) so small/unknown artists and hit-only libraries still flow cleanly without deadlocking playback
- **Year & Decade Filter**: per-profile `From year` / `To year` range with quick decade buttons (`60s`-`20s`), missing-year handling, and configurable **Year source** (local LMS tag only, local tag with **MusicBrainz** fallback when missing, or MusicBrainz original first-release year first — keyless, sequential 1 req / 3.5s background queue with 503/429 backoff, original release-group matching, 90-day local cache)
- Fast candidate filtering: batches `tracks_persistent` `rating` and `lastPlayed` lookups into a single SQL query per response and builds the cooldown snapshot once per attempt
- **Library Views (Virtual Libraries)**: restrict DSTM mixes to the entire library, the player's active Library View (`Slim::Music::VirtualLibraries->getLibraryIdForClient`), or a fixed Library View ID via SQL lookup on `library_track`
- **Multiple Mix Profiles**: define multiple named profiles (default: Default Flow, Focus, Discovery); manage them from tabs at the top of the settings page with `+` to add and a quick Duplicate button. New profiles inherit global taste defaults and show an inline warning if required account details are missing
- **Quick Controls outside Settings (v1.3.0 / v1.3.1)**:
  - **Extras -> OmniFlow Live** (`plugins/OmniFlow/live.html`): standalone responsive page with its own bundled icon (`icon.svg`), reachable from **Default skin**, **Material Skin**, and **iPeng** Extras with player switcher, active profile switcher, **Start mix from playing track**, proactive shuffle warning, and the full Live DSTM feed (Top 5 swap + 1-click Block artist/track + Undo).
  - **Native app menu (SqueezeCtrl, Touch, Radio, Duet, Squeezer, OrangeSqueeze, JSON-RPC)**: registered under both **Extras** and **Settings** with profile switching, **Start mix from playing track**, and a native **Live DSTM feed** mirroring the Settings live view (round headers with source and seed, readable localized scores, grouped **Top 5 alternatives** submenu with playlist slot picker, compact positional action tokens, and confirmation feedback: `omniflow live`, `omniflow liveround`, `omniflow trackactions`, `omniflow top5`, `omniflow trackmenu`, `omniflow replace`, `omniflow exclude`).
  - **Now Playing & Playlist Context Menu**: click **More -> Start OmniFlow mix from here** on any local track, or **More -> OmniFlow Live** from Now Playing / Playlist to jump directly to profile switching, Live DSTM rounds, and that track's block/alternative actions automatically across Material Skin, SqueezeCtrl, and SqueezePlay clients.
  - **Classic player menu (Boom, Classic, Transporter, Receiver)**: also exposed as a top-level **OmniFlow** item in the classic player menu via LMS `setMode` for quick profile switching and starting a mix from the playing track.
  - **CSRF note**: `protectCommand(['omniflow'])` is only active when LMS `csrfProtectionLevel > 0` (default `0`); when enabled, Jive/JSON-RPC or web clients without matching `X-Requested-With` or `Referer` headers receive HTTP 403.
- **Test Profile tab (dry run, score breakdown, steering & Live DSTM Feed)**: preview up to **50 tracks** (configurable 30s-120s time limit, default 60s; runs a single pass per round without retries for fast previews) for any profile with per-track acoustic/taste/popularity score breakdowns, localized rejected candidate examples, one-click **Replace** / **Remove** / **Exclude artist or title** steering before clicking **Play now**, plus a **Live DSTM feed** showing recent real playback rounds per player, their **Top 5 alternative candidates** with one-click replacement directly into the active player playlist, and instant profile exclusions
- **Separate General Settings page**: MusicIP and Bliss Mixer server hosts/ports, HTTP timeout, rating source, path mapping, taste cache & accounts, and debug logging live on their own **General Settings** page under **Settings -> Advanced** (also linked directly from the Mix Profiles tab bar)
- Path mapping disabled by default (leave both prefixes empty when LMS and MusicIP share the same music path)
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
3. Under **Settings -> Advanced -> OmniFlow - General Settings**, verify the MusicIP (`127.0.0.1:10002`), Bliss Mixer (`127.0.0.1:12000`), or AudioMuse-AI (`127.0.0.1:8000`) server settings. Leave prefixes empty unless LMS and MusicIP use different root paths; Bliss Mixer resolves LMS media directories automatically and falls back to the installed LMS Bliss Mixer plugin if needed. AudioMuse-AI supports an optional HTTPS toggle, Bearer token (never logged or exported in backups), multi-server ID, and a **Test AudioMuse-AI connection** button. Note: **MusiCNN** works on all AudioMuse-AI versions; **CLAP**, **Semantic Grove**, **Hyperbolic**, and **Song Alchemy** require a recent AudioMuse-AI server build with those endpoints enabled.
4. Under **Settings -> Advanced -> OmniFlow**, switch between profile tabs (or click `+` to add one) to choose MusicIP, Bliss Mixer, or AudioMuse-AI (MusiCNN, CLAP, Semantic Grove, Hyperbolic similar/roots/niche, or Alchemy multi-seed blend) and customize filters and Library Views per profile.
5. Enable the desired profile per player under **Settings -> Player -> Don't Stop The Music -> OmniFlow**.

## Automated Releases (GitHub Actions)

Before tagging a release, run `prove -q t/` locally so broken builds are never tagged (tip: add it to `.git/hooks/pre-push` for tag pushes).

Pushing a version tag (e.g. `git tag v1.9.0 && git push origin v1.9.0`) triggers `.github/workflows/release.yml`, which validates versions in `OmniFlow/Plugin.pm` and `OmniFlow/install.xml`, builds `OmniFlow.v1.9.0.zip`, publishes the GitHub Release asset, and updates `repo.xml` with the new download URL and SHA-1 checksum.

# OmniFlow Quick Manual

## 1. Requirements

* **Lyrion Music Server (LMS)** with the built-in **Don't Stop The Music (DSTM)** plugin enabled.
* At least one acoustic mixer: **Bliss Mixer** (LMS plugin or standalone server), **MusicIP**, or **AudioMuse-AI** (Docker / HTTP server).

## 2. Install

1. In LMS, go to **Settings → Plugins → Additional Repositories**.
2. Add: `https://raw.githubusercontent.com/CypherMK/Lyrion-OmniFlow/main/repo.xml`
3. Install **OmniFlow** and restart LMS.

## 3. One-Time Setup (General Settings)

Go to **Settings → Advanced → OmniFlow — General Settings**:

* **Servers:** Set your **MusicIP**, **Bliss Mixer**, and/or **AudioMuse-AI** host and port (plus HTTPS, optional Bearer token, server ID, and connection test for AudioMuse-AI, and path mapping for MusicIP).
* **Accounts (optional):** Enter your **ListenBrainz** username (no key needed) or **Last.fm** credentials for personal taste weighting.
* **Cache & Logs:** Keep default cache periods (30 days for hits, 90 days for MusicBrainz years); enable **Debug logging** only when troubleshooting.

## 4. Configure Mix Profiles

Go to **Settings → Advanced → OmniFlow** (Mix Profiles):

* **Tabs:** Switch profiles, click **`+`** to create a new profile (starts in **EZ Mode** Level 4), or click **Duplicate** to copy an existing profile.
* **EZ Mode (v1.8.0):** Enable **EZ Mode** to let the 7-step Popular <-> Adventurous slider manage ratings (`60`/3★ max floor, unrated mixed by target ratio so unrated libraries still play), popularity, variety, drift, soft bias, and AudioMuse-AI engine (**MusiCNN** baseline). Unchecking it restores your saved previous manual settings automatically. Choose your **Mix Engine** below and check **General Settings** for its server connection.
* **Mix Engine:** Pick **MusicIP**, **Bliss Mixer**, or **AudioMuse-AI** (with engine selector for MusiCNN, CLAP + optional text prompt, Semantic Grove, Hyperbolic similar/roots/niche, or Alchemy blend, plus vocal mode, mood similarity, radius similarity, radial spread, Alchemy sampling temperature, and optional Excluded-artist SUBTRACT + distance), and configure cooldowns.
* **Library View:** Restrict the profile to your full library, the player's active Library View, or one fixed view.
* **Ratings & Unrated:** Set the minimum star rating (`0` = no minimum) and whether unrated tracks are excluded, allowed, or mixed in at a target ratio (`X per Y tracks`). When a round falls short under Artist Focus (`artist_hits`/`deep_cuts`) or would otherwise be empty in Album Mode, OmniFlow fills the gap with eligible unrated candidates instead of stalling playback (set **Fallback Behavior** to `stop_strict` to enforce the ratio strictly; low-rated tracks below `minRating` are never added).
* **Exclusions & Duration:** Filter out genres, artists, folders, keywords, compilations, duplicate song versions (remasters/live/edits), and overly short or long tracks.
* **Global Hits Filter (no API key needed):** Choose **Prefer hits** or **Hits only** (`Relaxed >= 35`, `Normal >= 60`, `Strict >= 80`). **Auto** mode uses free **Deezer** + **ListenBrainz** (plus optional Last.fm) and keeps the highest score.
* **Artist Hits & Deep Cuts (Track Mode):** Choose **Prefer artist hits** or **Prefer Deep Cuts** with your preferred Top-N cutoff (`1–100`, presets Top 3 / 5 / 10 / 25). Combines ListenBrainz, Deezer, and optional Last.fm with local homonym checks and safe fallback across Track Mode and similar artists (unless Stop strict is selected).
* **Year & Decade Filter:** Click a decade preset (`60s`–`20s`) or enter years. Choose whether to read local tags only, fall back to **MusicBrainz** for missing years, or look up MusicBrainz original release years first *(note: MusicBrainz lookups are throttled to 1 track per 3.5s on cold cache)*.
* **Taste Profile (optional):** Blend your ListenBrainz / Last.fm top artists into track ordering without bypassing filters.

Click **Apply** to save.

## 5. Preview & Start Playing

* **Test Profile:** Open the **Test Profile** tab in OmniFlow settings to preview up to 50 matching tracks and see what was skipped, then click **Play now** to send them to any player.
* **Automatic DSTM Playback:** Go to **Settings → Player → Don't Stop The Music** and select your **OmniFlow: \<Profile Name\>** mix for that player. When the queue nearly finishes, OmniFlow refills it automatically.

## 6. Quick Troubleshooting

* **0 tracks added / falls back to another mix:** Your filters (e.g., strict hits + narrow decade + high min rating) are too tight for the seed track, or external caches are still warming up in the background. Relax one rule or run **Test Profile** to see the exact skip counts.
* **AudioMuse-AI after a full LMS rescan:** Because AudioMuse-AI stores and queries LMS track IDs (including seed IDs), re-sync AudioMuse-AI with LMS whenever you perform a full library wipe/rescan (incremental scans keep existing IDs intact). OmniFlow verifies returned IDs against track title and artist and falls back to name lookup if IDs drift, but re-syncing keeps seed matching accurate.
* **After an update:** Always restart LMS and hard-refresh the browser page (**Ctrl+Shift+R**).

## Development & AI Transparency

This plugin is developed with AI-assisted engineering for architectural consistency, robust Perl state-machine design, comprehensive unit testing, and documentation. DSTM queue handling, MusicIP / Bliss Mixer / AudioMuse-AI integration, SQL and cooldown filtering, and metadata/popularity lookups are verified against automated Perl TAP tests and live Lyrion Music Server installations.

Pull requests and feedback in the [Lyrion community forum](https://forums.lyrion.org/forum/user-forums/3rd-party-software/1847241-announce-omniflow-intelligent-dstm-mix-engine) are always welcome!
