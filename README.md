# iFinder

A local-first macOS launcher based on the SwiftUI and AppKit source of Tinycast. Use one keyboard shortcut for apps, commands, files and indexed video moments. See the [project plan](docs/PLAN.md) for the current scope, design decisions and remaining work.

## Launcher controls in 0.3.1 (build 4)

- Open the launcher with your configured shortcut, for example **Option-Space**. Use the gear beside **Suggestions** or go to **Settings → General → Show suggestions** to hide frequent items. Choose **Window mode → Compact** for a smaller opening view.
- Enable AI in Settings and select **Apple Intelligence** on a supported Mac. Type a question in the launcher and press **Tab** to send it to Quick AI. The launcher identifies Apple Intelligence when it is the default model.
- Set **Hyper Key** to Caps Lock in General and assign shortcuts to commands. For example, bind Hyper+F to **Search Files** and Hyper+W to **Paste Sequentially**. Repeated presses paste progressively older clipboard entries. Copying something new or waiting a minute restarts the sequence.
- If Hyper Key becomes unavailable after replacing a local build, check the macOS permission shown in General and review Input Monitoring for iFinder. Relaunch after granting access. The app checks for key presses and releases before it remaps Caps Lock.

## Search a video for this session

1. Open `iFinder.xcodeproj` in Xcode 27 with Swift 6.4 or later. Select the iFinder scheme and run the Debug build on an Apple silicon Mac running macOS 26 or later.
2. Pick a launcher shortcut in onboarding. File Search starts off with **no folders selected**. In Settings → File Search, add a small local test folder (and review exclusions) **while File Search is still off**, then turn File Search on. Ordinary readable folders work without Full Disk Access; macOS-protected folders (`Desktop`, `Documents`, `Downloads`, `Library`, Mail) still require permission or Full Disk Access. Include file results in the launcher is selected by default for new settings.
3. Find a local MOV, M4V or MP4 by filename. Press ⌘K and choose **Index Video for This Session**. Wait for the completion message.
4. Open the same launcher and type at least three characters of a visible title or recognizable image label. A matching row shows the timestamp and a short excerpt. Press Return to play from the matched frame in iFinder. Escape closes the player.
5. Use **Remove from Scene Search** on the file to forget it. The prototype holds at most 20 videos in memory. Quitting, disabling File Search, losing access, clearing scopes, or changing the folder/exclusion policy clears the scene catalog and removes stale snapshots immediately. The independent filename index persists while enabled.

## Persistent search

Turn on content indexing separately in File Search settings to retain text, PDF pages, Vision OCR and video evidence across launches. Dependency trees and source code bodies are skipped. Local EmbeddingGemma 2 support uses the GemmaEmbed Metal package. Model files are separate downloads. Results can miss short scenes or match unrelated images. Search does not transcribe dialogue. Use `f ` to browse files and inspect available moments.

## Vault preview

**Use disposable fixtures only.** A successful move removes the original. Keep an independent backup and recovery information. The current development build still needs signed upgrades, interrupted moves and full recovery testing. Avoid importing originals into 0.2.0, which had data-loss bugs.

Type `PV` followed by a space for Private Vault, or `PVH` followed by a space for Hidden Vault. Review Smart Scanner candidates before moving them. The default destination for that selection is Hidden. Change the destination and optionally name a group such as `27 December`. Each file retains its original restore location. A vault cannot remove copies already held by other apps, snapshots or backups.

## Built-in launcher tools

- `g `, `yt `, `wiki `, `gh `, `r ` and `amz ` open browser searches on Return. Settings → Extensions controls optional live Google, YouTube and Wikipedia queries. Enabling these sends prefixed terms before Return. YouTube video results require a personal API key and use quota.
- `45 usd` converts to the regional currency. Use `45 usd to inr` for a specific target. When a conversion needs rates, iFinder downloads a fixed [daily USD table](https://github.com/fawazahmed0/exchange-api) through jsDelivr with a Cloudflare fallback. The request omits your query, amount and chosen currencies. Rates are cached for 24 hours. The refresh button retries immediately. An existing `Rates/fiat.json` or `Rates/crypto.json` in Application Support overrides the corresponding feed. Ordinary arithmetic stays local.
- `ip`, `wifi`, `brew`, `kill` and `pick color` provide network, package, process and color tools. Public IP lookup and automatic Homebrew searches require opt-in.
- `qr ` plus text copies a QR image on activation. `keep awake` offers a timer or cancellation. `keyboard brightness` opens Keyboard Settings.

## Development

The Xcode project packages the app, icon, localizations and helpers. The root Swift package is a build and test harness. The scene engine is a separate local package linked into the launcher.

```sh
xcodebuild test -project iFinder.xcodeproj -scheme iFinder -destination 'platform=macOS' -derivedDataPath build/DerivedData -parallel-testing-enabled NO
swift test --package-path Modules/SceneSearch
node Scripts/check-settings-search.js
node Scripts/check-localizations.js
python3 Scripts/check-independence.py
```

Development and release builds use separate, local bundle IDs and ad hoc signing. Rebuild locally for updates. No upstream update channel is configured. Ad hoc builds may need fresh macOS permissions after rebuilding.

## Source and license

Based on [Tinycast revision d86200b](https://github.com/abue-ammar/tinycast/tree/d86200bc53eb5a7a34c52b66bd664e31023f9579), copyright 2026 Abue Ammar. Personal modifications began December 25, 2026 and include app identity, service removal, build compatibility, and video scene search. The source archive SHA-256 is `8addd6870bf3261591057c0a0982b386f5832d621651226dbe1d8f4f202e0f76`. Retain the [GNU AGPL v3 or later](LICENSE) and [third-party notices](NOTICE.md). Deep Digger is a behavioral reference. No Deep Digger code, model files, database or credentials are used.
