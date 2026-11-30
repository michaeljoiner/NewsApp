# News App: RSS Reader & More

A native Mac news reader written in SwiftUI. It reads RSS, Atom and JSON Feed, pulls clean article text out of messy web pages, and lays your feeds out as a newspaper front page or a full-screen TV channel. There's no account to create, no server behind it and no analytics. Your library lives on your Mac, and iCloud sync is there if you turn it on.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue)
![Swift 6.2](https://img.shields.io/badge/Swift-6.2-orange)
![License: MIT](https://img.shields.io/badge/License-MIT-green)
[![CI](https://github.com/michaeljoiner/NewsApp/actions/workflows/ci.yml/badge.svg)](https://github.com/michaeljoiner/NewsApp/actions/workflows/ci.yml)

**[Download on the Mac App Store](https://apps.apple.com/us/app/news-app-rss-reader-more/id6768790083?mt=12)**, or build it yourself from this repo.

![The three-pane reader: sources, headlines and a clean article view](screenshots/v14/01-reader.png)

## Why it's different

- **A reader view that holds up.** Articles go through a native extractor first. When a page beats it, the app escalates to [Mozilla Readability](https://github.com/mozilla/readability) (the engine behind Firefox Reader View) and then scrubs what's left: player chrome, author bios, share bars, empty lists, stray bylines. The cleanup rules are tested against a corpus of more than a hundred real articles.
- **More than feeds.** Live event coverage from [GDELT](https://www.gdeltproject.org) in 13 languages, public odds and price history from [Polymarket](https://polymarket.com), subreddits and YouTube channels with their own reader layouts, and live news radio from around the world.
- **Private by default.** Everything is stored in the app's sandbox, and the app talks only to the feeds and services you add. Sync is optional and goes through your own private iCloud database or your own Feedbin, NewsBlur or Google Reader API account.

## Screenshots

| Daily Digest | TV Mode |
| --- | --- |
| ![Newspaper-style Daily Digest front page](screenshots/v14/03-daily-digest.png) | ![Full-screen TV mode with photo, headline, weather and QR code](screenshots/v14/07-tv.png) |
| **Color moods** | **Typography presets** |
| ![The same window in seven color moods](screenshots/v14/04-color-moods.png) | ![Typography presets with live previews](screenshots/v14/05-typography.png) |
| **Liquid Glass** | **Radio** |
| ![Behind-window glass with the desktop showing through](screenshots/v14/06-liquid-glass.png) | ![Built-in news radio directory](screenshots/v14/08-radio.png) |
| **iCloud sync** | |
| ![Optional iCloud sync settings](screenshots/v14/02-icloud.png) | |

## Features

**Reading**
- RSS 2.0, Atom 1.0 and JSON Feed, with feed discovery: paste a site URL and the app finds its feeds.
- Sites without a feed can still be followed. The app reads schema.org data, Open Graph tags and page structure, and you can point it at CSS selectors yourself.
- Reader and Preview modes for every article. Preview is a web view with a built-in content blocker.
- Daily Digest: a front page built from your feeds, with a lead story, secondary headlines and sections from your categories.
- TV Mode: a full-screen, lean-back view with photos, Ken Burns motion, local weather, and a QR code that opens the story on your phone.
- Seven color moods (Dark, Light, Sepia, Rosé, Lavender, Ocean, Forest) plus an amber-on-black Terminal mode, eight typography presets, adjustable type scale and line spacing, and an optional Liquid Glass window.
- Offline reading: articles and images can be fetched ahead of time.
- Keyboard navigation across the sidebar, article list and reader.

**Organizing**
- Categories, custom lists, Unread and Bookmarks, and a drag-and-drop sidebar organizer.
- Topics: saved keyword searches that work like smart lists across every feed, with optional notifications when new matches arrive.
- Filter rules that mute, collapse, mark read, star or notify on matching stories.
- OPML import and export.
- Configurable refresh interval and article retention. Bookmarks are never deleted.

**Sources**
- GDELT topic feeds, Polymarket markets, Reddit, YouTube, and news radio (NPR, CBC, France Info, WNYC and more, or add your own stream URL).

**Sync (all optional)**
- iCloud: feeds, categories, read and starred state, bookmarks, topics, radio stations and sidebar layout, through your private CloudKit database.
- Feedbin, NewsBlur, and Google Reader API services (FreshRSS, BazQux, The Old Reader). Credentials are stored in the Keychain.

**System integration**
- Widgets, a Share extension for saving links from other apps, Shortcuts and Siri actions (open a topic, save a link, mark all read, play the radio), and `newsapp://` deep links.

## Build from source

### Requirements

- macOS 14 or later to run the app
- Xcode 26 or later (Swift 6.2) to build it
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) for the app bundle and Xcode project: `brew install xcodegen`

### Quick start

```bash
git clone https://github.com/michaeljoiner/NewsApp.git
cd NewsApp
swift build                      # compile
swift test                       # run the test suite
./scripts/make_app_bundle.sh     # build a runnable, ad-hoc signed app
open build/NewsApp.app
```

`make_app_bundle.sh` generates the Xcode project from `project.yml`, builds the app with its widget and share extensions, compiles the icon, bundles resources and signs the result. Pass `debug` for a debug build. Ad-hoc builds run fine on your own Mac. iCloud sync and the shared app group (used by the widgets and the Share extension) need a real team ID, described next.

### Using your own team and bundle ID

All identifiers come from [`Config/Signing.xcconfig`](Config/Signing.xcconfig). Out of the box the bundle ID is `com.example.newsapp` and no team is set. To use your own, create a local override that git ignores:

```bash
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
```

Then edit the two values:

```
DEVELOPMENT_TEAM = ABCDE12345
NEWSAPP_BUNDLE_ID = com.yourname.newsapp
```

Everything else is derived from those:

| What | Value |
| --- | --- |
| App | `$(NEWSAPP_BUNDLE_ID)` |
| Widgets / Share extension | `$(NEWSAPP_BUNDLE_ID).widgets` / `.share` |
| App group | `$(DEVELOPMENT_TEAM).$(NEWSAPP_BUNDLE_ID)` |
| CloudKit container | `iCloud.$(NEWSAPP_BUNDLE_ID)` |

The entitlements files and Info.plists reference these build settings, and the app reads its app group and CloudKit container from Info.plist at runtime, so there are no IDs to change in Swift code. Both `make_app_bundle.sh` and the Xcode project pick up the override.

For iCloud sync, create the CloudKit container `iCloud.<your bundle ID>` in your developer account and enable the iCloud capability for the app ID. Without it, the iCloud settings pane reports sync as unavailable and nothing else changes.

### Working in Xcode

```bash
xcodegen generate
open NewsAppMac.xcodeproj
```

The `NewsApp` scheme builds the app and both extensions. The generated project is git-ignored, so regenerate it after changing `project.yml`.

### Signing a build for distribution

`make_app_bundle.sh` reads these environment variables: `CODE_SIGN_IDENTITY` (defaults to ad-hoc `-`), `PROVISIONING_PROFILE`, `WIDGET_PROVISIONING_PROFILE`, `SHARE_PROVISIONING_PROFILE`, `ENTITLEMENTS_FILE` (use `NewsApp.cloud.entitlements` for iCloud), `TEAM_ID`, `BUNDLE_IDENTIFIER`, `APP_VERSION`, `BUILD_NUMBER`, and `UNIVERSAL=1` for an arm64 + x86_64 build.

## Architecture

The app is a single SwiftUI module. SwiftPM builds it and runs the tests; XcodeGen (`project.yml`) builds the shippable app with its extensions.

```
Sources/NewsApp/
  NewsAppApp.swift   App entry point and scene setup
  Models/            Plain data types: Article, Feed, Topic, Account, RadioStation, FilterRule, sidebar selection
  Stores/            Observable state and persistence: FeedStore (the hub), PersistenceStore,
                     SettingsStore, AccountsStore, ArticleContentStore, RadioStore
  Services/          Networking, parsing and extraction
    FeedFetcher, FeedParser, FeedDiscovery, OPMLService, WebsiteScraper
    ReaderExtractor + Reader*        Article extraction and cleanup (Readability.js escalation)
    Sync/                            Feedbin, NewsBlur and GReader engines behind one SyncEngine protocol
    CloudSyncManager*                iCloud sync on CKSyncEngine, plus cross-device topic alerts
    GDELTService, PolymarketService, RadioPlayer, SharedWeatherService
    NewsAppIntents, NewsAppDeepLink, WidgetSnapshotWriter, OfflinePrefetcher
  Views/             SwiftUI views
    MainSplitView                    Three-pane layout
    MasonryCardsView                 Daily Digest front page
    TVView/                          TV Mode
    ReaderView, ReaderDocumentView   Article reader
    Reddit/YouTube/Polymarket views  Source-specific readers
    Components/                      Shared building blocks (WebView, LiquidGlass, favicons)
  Resources/         Readability.js, content-blocker rules, seed feeds, fonts, privacy manifest
SystemExtensions/    Widgets and Share extension, plus the app's Info.plist
Config/              Signing.xcconfig (team, bundle ID, app group, CloudKit container)
Tests/NewsAppTests/  XCTest suite
scripts/             App bundling, UI smoke test, reader-extraction corpus tools
```

How an article reaches the screen: `FeedFetcher` downloads a feed, `FeedParser` turns it into `Article` values, and `FeedStore` merges them into the library and saves it through `PersistenceStore`. When you open an article, `ReaderExtractor` fetches the page, tries the native extractor, escalates to Readability.js in a hidden web view when the result looks thin, and runs the HTML through the `Reader*` cleanup and sanitizer passes before `ReaderDocumentView` renders it.

Dependencies are few on purpose: [SwiftSoup](https://github.com/scinfu/SwiftSoup) for HTML parsing, a bundled copy of [Mozilla Readability](https://github.com/mozilla/readability) (Apache 2.0), and the [Bergoom](https://github.com/dchest/bergoom) typeface (SIL OFL 1.1) for Terminal mode. Everything else is Apple frameworks.

## Testing

```bash
swift test
swift test --filter ReaderExtractorTests    # one suite
```

The suite covers feed parsing, reader extraction and cleanup, the three sync engines (against a mock transport), persistence, iCloud sync logic and sidebar ordering. It runs offline. A few tests reach the network only when you ask:

- `NEWSAPP_LIVE_SCRAPE_TEST=1` runs the live website-scraper check.
- `READER_CORPUS_DIR` and `READER_CORPUS_OUT` run the reader corpus harness over saved pages (see [`scripts/extraction_corpus_README.md`](scripts/extraction_corpus_README.md)).

`scripts/ui_smoke_test.sh` launches a built app with a throwaway home directory and checks that it starts cleanly.

CI runs `swift build`, `swift test` and an unsigned Xcode build of the app on every push and pull request.

## Contributing

Bug reports, feed URLs that extract badly, and pull requests are all welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for setup and what makes a pull request easy to merge. Please report security problems privately as described in [SECURITY.md](SECURITY.md).

## Privacy

The app has no backend and collects no analytics. The full policy is in [PRIVACY.md](PRIVACY.md).

## License

MIT. See [LICENSE](LICENSE). Bundled third-party components keep their own licenses: Readability.js (Apache 2.0, `Sources/NewsApp/Resources/Readability-LICENSE.md`) and Bergoom (SIL OFL 1.1, `Sources/NewsApp/Resources/Fonts/Bergoom-LICENSE.md`).
