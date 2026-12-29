# iFinder

A local-first macOS launcher based on the SwiftUI and AppKit source of Tinycast. Use one keyboard shortcut for apps, commands, files and indexed video moments. See the [project plan](docs/PLAN.md) for the current scope, design decisions and remaining work.

Filename indexing now shares duplicate names more efficiently. The launcher and clipboard use faster Swift matching for eligible text, and Apple Accelerate normalizes content embeddings. Existing indexes remain readable. See the [performance measurements and regression tests](docs/NATIVE-PERFORMANCE.md) for the workloads, limits and rollout checks.

## Current release: 0.3.5 (build 8)

Installed locally at `/Applications/iFinder.app` (**`35.30 MiB` / `36 MB` on disk**, `P3b` stripped with detached `.dSYM` at `build/symbols/iFinder-0.3.5-build8.app.dSYM`, UUID `CB2690D9-3566-3663-BD79-EA0BA5B57687`). Single rollback backup: `build/backup/iFinder-previous.app` (`0.3.4` build `7`, registered in `Rollback.plist`).

- **Single-instance & lean Settings (`O1`–`O6`):** Atomic `MainInstance` `flock` + PID-verified `LaunchRelay` prevents duplicate main processes and dual SQLite writers. Settings runs in a lifecycle-scoped child (`SettingsCore`) with lazy `AppCore` services, paged Vault/scanner IPC, and **Settings → General → System Health** reporting Main, Settings, and Combined physical footprint (`51.0 MiB` settled main idle at `30 s`, `0.0%` CPU, `0` idle wakeups/s, `74.9 ms` spawn).
- **Pomodoro Focus History & notch drop:** Endless work → short/long break loop; pause (during work or break) counts as distraction; reset-at-start stops ticking; only **productivity**, **break**, and **distraction** are tracked (sleep/shutdown gaps excluded). Splits at real local calendar midnight (DST-safe), stores compact integer ms totals (`< 5 MB/year`, no activity titles), renders a 12-month scrollable 7-day cube grid, and drops a one-shot notch droplet (`Take a break` / `Welcome back`) honoring `Minimal` / `Balanced` / `Playful` motion feedback and Reduce Motion.
- **Multi-select File Search & Private Vault:** Optional checkboxes, `⌘`-click, Shift-range, layout-safe `⌘A`, `Space`, and `Esc`. Normal files support Share and collision/cycle-safe Move (`renameatx_np` `RENAME_EXCL`). Vault supports authenticated Restore, Move, and Share via private temporary exports cleaned on completion, cancel, lock, and relaunch.
- **35 widgets (`24` native + `11` classic):** Multi-page widget bar with Previous/Next chevrons, static permission-free gallery previews, and zero hidden polling. Native cards include Focus Timer, Audio & AirPods, Battery, Reminders, Mood Modes, Quick Capture, Apple Shortcuts, Rooms, File Shelf, Downloads, Clipboard Favorites, Countdown, Today, Storage, Wi-Fi, Color Palette, Daylight, Year Progress, Photo, Habit, Daily Word, Breathing Break, **Mic & Camera (`Sensors`)**, and **Trash**. Flight Tracker stays hidden pending an owner-chosen provider.
- **Native tool windows & offline developer utilities:** `remind`, `event`, `scratch` (persistent 256 KiB-capped Scratchpad), `shelf` (Vault-guarded, collision-safe File Shelf), and `drives` (off-main volume scan with safe confirmed Eject); offline `clean`, `case`, `epoch`, `http`, `regex`, `diff` (with `|`), **`jwt`** (local unverified decode + `exp` countdown), and **`hash`** (SHA-256 / SHA-512), alongside `ocr` (`SCContentFilter` excluding iFinder windows + `T` to translate), `bt`, `shield`, `port`, `img`, `pdf`, `tr`, `qr`, `json`, `b64`, `urlenc`/`urldec`, and `uuid`.
- **Launcher controls:** Open the launcher with your configured shortcut (e.g. **Option-Space**). Use **Settings → General → Show suggestions** or **Window mode → Compact** to customize layout. Enable AI in Settings and select **Apple Intelligence** on a supported Mac; existing local chats never silently fall back to an API provider when Apple Intelligence is disabled. Set **Hyper Key** to Caps Lock in General and assign shortcuts (e.g. Hyper+F **Search Files**, Hyper+W **Paste Sequentially**). If Hyper Key or permissions reset after replacing an ad-hoc build, re-grant access in System Settings and relaunch.

## Search a video for this session

1. Open `iFinder.xcodeproj` in Xcode (or build with Swift 6.4+ CLT using `MacOSX26.5.sdk` and `-DIFINDER_SDK26`) on an Apple silicon Mac running macOS 26 or later.
2. Pick a launcher shortcut in onboarding. File Search starts off with **no folders selected**. In Settings → File Search, add a small local test folder (and review exclusions) **while File Search is still off**, then turn File Search on. Ordinary readable folders work without Full Disk Access; macOS-protected folders (`Desktop`, `Documents`, `Downloads`, `Library`, Mail) still require permission or Full Disk Access. Include file results in the launcher is selected by default for new settings.
3. Find a local MOV, M4V or MP4 by filename. Press ⌘K and choose **Index Video for This Session**. Wait for the completion message.
4. Open the same launcher and type at least three characters of a visible title or recognizable image label. A matching row shows the timestamp and a short excerpt. Press Return to play from the matched frame in iFinder. Escape closes the player.
5. Use **Remove from Scene Search** on the file to forget it. The prototype holds at most 20 videos in memory. Quitting, disabling File Search, losing access, clearing scopes, or changing the folder/exclusion policy clears the scene catalog and removes stale snapshots immediately. The independent filename index persists while enabled.

## Persistent search

Turn on content indexing separately in File Search settings to retain text, PDF pages, Vision OCR and video evidence across launches. Dependency trees and source code bodies are skipped. Local EmbeddingGemma 2 support uses the GemmaEmbed Metal package. Model files are separate downloads. Results can miss short scenes or match unrelated images. Search does not transcribe dialogue. Use `f ` to browse files and inspect available moments.

## Vault preview

**Use disposable fixtures only.** A successful move removes the original. Keep an independent backup and recovery information. The current development build still needs signed upgrades, interrupted moves and full recovery testing. Avoid importing originals into 0.2.0, which had data-loss bugs.

Type `PV` followed by a space for Private Vault, or `PVH` followed by a space for Hidden Vault. Both open an expanded File Search-style browser with List/Grid toggle, privacy blur toggle, encrypted in-memory thumbnails, split preview + info pane, and `Space`/`⌘Y` Quick Look floating in front of Settings. Review Smart Scanner candidates before moving them. The default destination for that selection is Hidden. Change the destination and optionally name a group such as `27 December`. Each file retains its original restore location. A vault cannot remove copies already held by other apps, snapshots or backups.

## Built-in launcher tools

- **Settings (`⌃⌘S`):** Pure `#000000` AMOLED dark mode with elevated gray cards, monochrome white line-art sidebar icons, 5 groups (**General**, **Launcher**, **Links & Commands**, **Search & Vault**, **Windows & AI** with Extensions inside Launcher), collapsible `58pt` icon-only sidebar (`⌃⌘S`), **System Health**, alias conflict owner naming, and **Motion Feedback** (`Minimal` / `Balanced` / `Playful`).
- **Dynamic Island Timer & Space shortcuts (`E13`):** Type `t20m`, `t80m` (1 h 20 m), `p20m5` (Pomodoro 20 m / 5 m), `sw` (stopwatch), or `ps` (stop active timer) and press **Space** immediately in root search. Active timers hug the MacBook notch / Dynamic Island area (or top center on non-notch displays); hover or click to expand **Pause/Resume**, **+1m**, **+5m**/**Skip**, **Reset**, and **Stop**. Type `pomo history` for the 12-month scrollable cube grid.
- **Built-in Extensions (`Settings → Extensions`):** Customize **Screen OCR**, **Bluetooth & AirPods Switcher**, **Timer / Pomodoro**, **Stopwatch**, **Port Manager / Kill Port**, **Local Image & PDF Actions**, and **Offline Translate** with an **alias**, **recordable hotkey (including Hyper Key)**, and **enable/hide checkmark**, plus 29 discoverable native tool examples. Third-party `.tcext` hosting stays disabled in Release pending signed distribution.
- **System & Screen helpers (`E11`, `E12`, `E15`):** `ocr` (or hotkey **Screen OCR**) drag-selects any screen region using Vision with code-indentation preservation (`C` cycles Auto/Code/Text). `bt` / `airpods` (or hotkey **Bluetooth & AirPods Switcher**) switches paired Bluetooth/CoreAudio outputs with on-demand battery info and a top HUD pill. `mood` / `shield` / `present` / `mood off` switch editable **Focus**, **Present**, **Chill**, and neutral **Off** modes in **Settings → System Actions → Privacy & Focus Shield** with a single **Switch Mood Shortcut** (`Focus → Present → Chill → Off → Focus`), optional per-mode hotkeys, and snapshot restore for Desktop icons, appearance, mic mute, distraction apps, Vault lock, Keep Awake, and optional Focus Shortcut.
- **Dev, Media & Messaging tools (`E16`–`E18`, `W1a`):** `port` / `kill port 3000` lists and stops listening TCP ports safely; `img compress|resize|strip|to ...` and `pdf merge|split` (also in File Search `⌘K`) process Finder selections locally and non-destructively; `tr es hello` / `tr en-ja thanks` uses strictly on-device macOS Translation packs; `wa <message>` / `wa +<digits> <message>` / `whatsapp <message>` opens a draft-only WhatsApp link.
- `g `, `yt `, `wiki `, `gh `, `r ` and `amz ` open browser searches on Return. Settings → Extensions controls optional live Google, YouTube and Wikipedia queries. Enabling these sends prefixed terms before Return. YouTube video results require a personal API key and use quota.
- `45 usd` converts to the regional currency. Use `45 usd to inr` for a specific target. When a conversion needs rates, iFinder downloads a fixed [daily USD table](https://github.com/fawazahmed0/exchange-api) through jsDelivr with a Cloudflare fallback. The request omits your query, amount and chosen currencies. Rates are cached for 24 hours. The refresh button retries immediately. An existing `Rates/fiat.json` or `Rates/crypto.json` in Application Support overrides the corresponding feed. Ordinary arithmetic stays local.
- `ip`, `wifi`, `brew`, `kill`, `pick color`, `json`/`jfmt`, `b64`, `urlenc`/`urldec`, and `uuid` provide local network, package, process, color, and offline dev tools. Public IP lookup and automatic Homebrew searches require opt-in.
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

*Localization:* `iFinder/Resources/Localizable.xcstrings` contains **3,235** keys translated across all 9 locales (`de`, `en`, `es`, `fr`, `ja`, `ko`, `pt`, `ru`, `zh-Hans`).

## Source and license

Based on [Tinycast revision d86200b](https://github.com/abue-ammar/tinycast/tree/d86200bc53eb5a7a34c52b66bd664e31023f9579), copyright 2026 Abue Ammar. Personal modifications began December 25, 2026 and include app identity, service removal, build compatibility, and video scene search. The source archive SHA-256 is `8addd6870bf3261591057c0a0982b386f5832d621651226dbe1d8f4f202e0f76`. Retain the [GNU AGPL v3 or later](LICENSE) and [third-party notices](NOTICE.md). Deep Digger is a behavioral reference. No Deep Digger code, model files, database or credentials are used.

### 2026-12-29 22:20 IST · Round 25 — Version 0.3.5 (build 8) installed

- [x] Six-department `/swarm` audit across `0.3.4 (7)` completed, High/Medium findings fixed (security, SIGPIPE, AZERTY `⌘A`/`⌘Q`, `settingsShareID` deadlock, Vault SHA-256, `NativeShelf`/`NativeToolWindow` safety, Mood rollback/discard, `SCContentFilter` OCR + `T` translate, 11 dead tool commands wired), plus new **`jwt`**, **`hash`**, **Mic & Camera (`Sensors`)**, and **Trash** widgets.
- [x] **538** new keys × 8 locales (**4,304** translations) merged into `Localizable.xcstrings` (`2,697` → `3,235`); 5/5 static checks passed (`1,108` files); root suite `3,578 / 3,579` + fixed `FileBatchAndVaultWireTests` `5 / 5`; `SceneSearch` `15 / 15`.
- [x] Installed stripped **`0.3.5 (8)`** (`35.30 MiB` / `36 MB`, binary `-59.4%`, detached `.dSYM` UUID `CB2690D9-3566-3663-BD79-EA0BA5B57687`, `atos` verified, sole backup `build/backup/iFinder-previous.app` = `0.3.4 (7)`, `Rollback.plist` written). Live O6 (`build/o6-035.json`): spawn `74.9 ms`, main `30 s` **`51.0 MiB`** footprint (`0.0%` CPU, `0` wakeups/s).
- [ ] Open: live GUI/disposable-Vault/Bluetooth/multi-display verification, wrapping remaining plain-String toast literals for translation, and full `--settings-cycles` O6 trace. See [WORK_LOG.md](WORK_LOG.md#2026-12-29-2220-ist--round-25--swarm-audit-034-vs-035-report--codex-handover).
