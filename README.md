# iFinder

A private macOS launcher based on the SwiftUI and AppKit source of Tinycast. Use one keyboard shortcut for apps, commands, files and indexed video moments. See the [project plan](docs/PLAN.md) for the current scope, design decisions and remaining work.

## Try the video search prototype

1. Open `iFinder.xcodeproj` in Xcode 27 with Swift 6.4 or later. Select the iFinder scheme and run the Debug build on an Apple silicon Mac running macOS 26 or later.
2. Pick a launcher shortcut in onboarding. File Search starts off with **no folders selected**. In Settings → File Search, add a small local test folder (and review exclusions) **while File Search is still off**, then turn File Search on. Ordinary readable folders work without Full Disk Access; macOS-protected folders (`Desktop`, `Documents`, `Downloads`, `Library`, Mail) still require permission or Full Disk Access. Include file results in the launcher is selected by default for new settings.
3. Find a local MOV, M4V or MP4 by filename. Press ⌘K and choose **Index Video for This Session**. Wait for the completion message.
4. Open the same launcher and type at least three characters of a visible title or recognizable image label. A matching row shows the timestamp and a short excerpt. Press Return to play from the matched frame in iFinder. Escape closes the player.
5. Use **Remove from Scene Search** on the file to forget it. The prototype holds at most 20 videos in memory. Quitting, disabling File Search, losing access, clearing scopes, or changing the folder/exclusion policy clears the scene catalog and removes stale snapshots immediately. The independent filename index persists while enabled.

Scene analysis currently uses Apple Vision and AVFoundation. It can miss brief scenes and cannot yet interpret arbitrary actions or spoken dialogue. The persistent SQLite FTS5 content index engine (`Sources/FileIndexing/Content/`) supports bounded text, code, PDF page, and Vision OCR extraction plus model-versioned Float32 vectors, and is ready to be connected to an explicit opt-in Settings toggle. The selected future model is EmbeddingGemma 2. There are no model weights in this repository.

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
