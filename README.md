<div align="center">
  <img src="assets/icon/owlsonic_app_icon.png" width="96" height="96" alt="OwlSonic logo" />
  <h1>OwlSonic</h1>
  <p><strong>Your personal music library, everywhere — mapped by mood and powered by Wave.</strong></p>

  <p>
    <strong>English</strong> · <a href="README.ru.md">Русский</a>
  </p>

  <p>
    <img src="https://img.shields.io/badge/Flutter-3.x-02569B?logo=flutter&logoColor=white" alt="Flutter" />
    <img src="https://img.shields.io/badge/Platforms-macOS%20%7C%20iOS%20%7C%20Android%20%7C%20Windows%20%7C%20Linux-222222" alt="Platforms" />
    <img src="https://img.shields.io/badge/Status-Beta%20(v0.1.0)-7C5CFF" alt="Status: Beta" />
    <img src="https://img.shields.io/badge/License-MIT-2ea44f" alt="License: MIT" />
  </p>
</div>

---

**OwlSonic** is an open-source, cross-platform personal music player and cloud library built with Flutter. It combines a fast local-first player, optional cross-device cloud sync and streaming, ML-powered **Mood Map** and **Wave** radio, synced lyrics, and multi-source music discovery & import — all in a single native app for desktop and mobile.

No account is required to use OwlSonic locally. Sign in only if you want your library, playlists, listening history, and ML analysis synced across your devices.

---

## Key Features

### Mood Map & Wave (ML-Powered Discovery)
- **Interactive 2D Mood Map** — visualizes your entire library on a valence/arousal plane derived from 512-dim CLAP audio embeddings and emotion analysis, complete with cover-art landmarks and manual mood overrides per track.
- **Wave Engine v2** — adaptive Gaussian mood proximity and seed-anchored CLAP similarity with four distinct modes:
  - **Stay** — lock tightly onto the current vibe and sonic texture
  - **Explore** — wander smoothly into adjacent corners of your library
  - **Lift** — gradually raise energy and intensity
  - **Calm** — wind down toward softer, lower-arousal tracks
- **1-Click Wave from Home** — launch a session straight from the Home hero card with instant vibe presets, or start a radio wave from any track, artist, or mood point (`My Library`, `Balanced`, or `Discover` mix).

### Local-First Library & Cross-Device Cloud Sync
- **Works Offline Without an Account** — play local audio files immediately with zero sign-up.
- **Optional OwlSonic Cloud** — email + password account with verification, audio upload, and cursor-based delta sync for tracks, playlists, likes, play history, and ML analysis across all your devices.
- **Smart Playback & Storage Modes** — playback automatically resolves the best available source: *local/offline file → local cache → short-lived signed-URL cloud stream*. Configure each device independently as **Stream** (caches played tracks up to 1 GB) or **Offline** (downloads your full cloud library).
- **Full Control Over Uploads** — auto-sync (with optional Wi-Fi-only) and explicit user confirmation before uploading pre-existing local music.

### Multi-Source Search, Catalog & Import
- **Unified Search** — search across your local/cloud library, the OwlSonic catalog, SoundCloud, and YouTube from one place.
- **Multi-Source Import** — import local audio files (including drag-and-drop on desktop), SoundCloud tracks, YouTube videos & playlists, and Spotify tracks, albums, & playlists (parsed from public embed pages `open.spotify.com/embed/...` and matched to SoundCloud/YouTube audio — no Spotify developer app or sign-in required; playlists up to 100 public tracks).
- **Discover, New Releases & Continuous Queues** — browse curated new releases, full artist catalogs, and album pages with seamless background queue loading.

### Synced Lyrics & Multi-Level Likes
- **Multi-Layer Synced & Plain Lyrics** — resolves time-synced (`.lrc`) and plain lyrics from embedded audio tags, local sidecar `.lrc` files, [LRCLIB](https://lrclib.net), and the shared OwlSonic cloud lyrics cache (`audio_lyrics`), with a dedicated synced lyrics view on both mobile and desktop.
- **3-Level Likes (`❤️` / `🔥` / `💎`)** — go beyond binary favorites; like intensity subtly boosts tracks in Wave recommendations and prioritizes landmarks on your Mood Map.

### Native Desktop & Mobile Experience
- **Desktop 3-Pane Shell (macOS, Windows, Linux)** — sidebar navigation, editorial Home view, persistent bottom player bar with quick likes & lyrics toggle, and a right-hand context panel for Queue & Lyrics.
- **Mobile App (iOS, Android)** — background audio playback, lock-screen / OS media controls (`audio_service`, MPRIS on Linux, SMTC on Windows), and adaptive layouts.
- **Organization & Insights** — playlists, artist & album pages, listening history, personal statistics, and full **English** and **Russian** localization.

---

## Platforms & Beta Status

OwlSonic is currently in **public beta (`v0.1.0`)**. All features live in a single unified Flutter codebase across five platforms:

| Platform | Layout | Audio Backend | Status |
|---|---|---|---|
| **macOS** | Desktop 3-pane shell | `just_audio` + `audio_service` | Active (beta builds) |
| **iOS** | Mobile | `just_audio` + `audio_service` | Active (beta builds) |
| **Android** | Mobile | `just_audio` + `audio_service` | Active (beta builds) |
| **Windows** | Desktop 3-pane shell | `just_audio_media_kit` + `audio_service_win` | Supported |
| **Linux** | Desktop 3-pane shell | `just_audio_media_kit` + `audio_service_mpris` | Supported |

> Web is intentionally not part of the current release scope.

Pre-built beta binaries will be published on the [GitHub Releases](https://github.com/somanyzero/openmusic/releases) page.

---

## Privacy & Local Control

- **Local-first by design** — no account is needed to organize and play local music.
- **Opt-in telemetry only** — crash reporting (Sentry) and anonymous product analytics (PostHog) are disabled until explicitly enabled in Settings. Performance tracing, session replay, HTTP request capture, and default PII collection remain disabled.

---

## Architecture & Tech Stack

OwlSonic uses **Layered Clean Architecture** with **Drift (SQLite, schema v28)** for local persistence and **flutter_bloc** for state management.

- **Backend (separate repository):** handles auth, devices, library metadata, uploads, signed-URL streaming authorization, delta sync, shared lyrics cache, quotas, and ML job orchestration.
- **Client ↔ ML:** the client never calls the ML worker directly. Canonical analysis (CLAP audio embeddings, zero-shot valence/arousal, E5 text embeddings) arrives via `analysis.upsert` sync events and is projected into local SQLite tables read by Mood Map and Wave.

<details>
<summary><strong>Project Directory Structure</strong></summary>

```text
lib/
├── main.dart
├── core/
│   ├── app_router/       # go_router (ShellRoute) + custom transitions
│   ├── bootstrap/        # app initialization, deferred startup, lifecycle
│   ├── config/           # OwlSonicApiConfig (dart-defines)
│   ├── di/               # get_it registration (di.dart) + BlocScope
│   ├── errors/           # sealed Failure hierarchy
│   ├── layout/           # breakpoints, adaptive desktop/mobile presentation
│   ├── network/owlsonic/ # API client, auth session, token store, installation id
│   ├── services/         # audio player, cloud sync, downloads, lyrics, Wave, imports…
│   ├── telemetry/        # opt-in Sentry & PostHog with consent guard
│   ├── themes/           # AppTheme
│   └── utils/            # AppLogger, generated locale keys, …
└── layers/
    ├── data/             # Drift (SQLite v28), data sources, models, mappers, repositories
    ├── domain/           # entities, repository contracts, domain services, use cases
    └── presentation/     # features/<feature>/{bloc,ui}, shared blocs/widgets
```

</details>

| Layer | Library |
|---|---|
| State management | `flutter_bloc` `^9.1.1` |
| Navigation | `go_router` `^17.1.0` |
| Local database | `drift` `^2.33.0` (SQLite, schema v28) |
| Audio playback | `just_audio` + `audio_service` (`just_audio_media_kit` on Windows/Linux) |
| Networking | `dio` `^5.9.2` |
| Dependency injection | `get_it` `^9.2.1` |
| Background downloads | `background_downloader` |
| Media processing | `ffmpeg_kit_flutter_new_audio` (LGPL-3.0 audio build; no GPL codecs) |
| External metadata | `youtube_explode_dart` |
| Secure storage | `flutter_secure_storage` |
| Telemetry (opt-in) | `sentry_flutter`, `posthog_flutter` |
| Localization | `easy_localization` (EN / RU) |
| Image caching | `cached_network_image` |

---

## Development & Building from Source

**Requirements:** Flutter SDK with Dart `^3.10.4` and a connected device, simulator, or desktop toolchain.

### Quick Start

```bash
git clone https://github.com/somanyzero/openmusic.git
cd openmusic

cp .env.example .env
flutter pub get
flutter run --dart-define-from-file=.env
```

### Build-Time Configuration (`--dart-define`)

| Define | Purpose |
|---|---|
| `OWLSONIC_API_BASE_URL` | OwlSonic backend URL (public config in `.env.example`). Without it, cloud features stay disabled and local mode works normally. |
| `OWLSONIC_ENV` | `development` (default), `staging`, or `production` |
| `SENTRY_DSN`, `SENTRY_ENVIRONMENT` | Optional opt-in crash reporting; disabled without a DSN |
| `POSTHOG_PROJECT_TOKEN`, `POSTHOG_HOST` | Optional opt-in analytics; disabled without a token |

### Release Builds

Reproducible release builds use [`tool/build_release.sh`](tool/build_release.sh) with public production config from `config/production.json`:

```bash
./tool/build_release.sh macos
./tool/build_release.sh ios
./tool/build_release.sh apk
./tool/build_release.sh windows
./tool/build_release.sh linux
```

### Common Commands

```bash
flutter analyze
flutter test
dart run build_runner build --delete-conflicting-outputs   # after Drift schema changes
dart run flutter_launcher_icons                            # after app icon changes
```

---

## License & Third-Party Notes

Released under the **MIT License** — see [LICENSE](LICENSE).

Experimental community integrations (SoundCloud, YouTube, Spotify) rely on third-party services; being open source does not by itself make automated access permissible under those services' terms of use. Users are responsible for complying with applicable laws and third-party terms.
