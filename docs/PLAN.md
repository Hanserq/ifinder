# iFinder development plan

## What the app should feel like

Press the launcher shortcut and type “train arriving in Tokyo”. The ordinary palette still shows apps, commands, calculator answers and file matches. A video row might read **Trip.mov  ▶  01:24  Tokyo Station**. Return should immediately play the relevant moment inside iFinder. ⌘K exposes file actions and Escape returns control to the user. Searching should never require a second launcher, separate Deep Digger window, account or query prefix.

The current prototype can find “Tokyo” if a frame contains that text. Recognizing the event “train arriving” without a caption is a later model and ranking milestone.

## What stays and what changes

| Area | Decision |
| --- | --- |
| Native interface | Keep the original palette, compact and expanded modes, keyboard navigation, gestures, focus, transitions, themes, accessibility and Reduce Motion. Change the name, app icon and menu bar mark. Check both appearances and both sizes in a running build. |
| Productivity | Keep apps, aliases, favorites, clipboard history, emoji, quicklinks, snippets, windows, notes, calendar, calculator, system actions, local commands, Apple Shortcuts and previews. Regression-test the most used workflows before changing layout. |
| App identity | Use `local.hanser.ifinder` and `local.hanser.ifinder.dev` for separate release and development data. Use `ifinder://` and `ifinder-dev://`. Do not import previous credentials, signing profiles, update keys, user defaults or databases. |
| Updates and support | Remove scheduled and manual checks, the release feed, download and install code, changelog links, support prompts, checkout and upstream contact links. Only the owner publishes builds. Keep license and attribution records. |
| APIs | Flight lookup is unavailable and hidden from the widget gallery. Currency conversion uses owner-provided `Rates/fiat.json` and `Rates/crypto.json` in the build’s Application Support folder when present. Missing feeds use a fixed daily USD table from [Exchange API](https://github.com/fawazahmed0/exchange-api) via jsDelivr or Cloudflare on demand. Queries and amounts remain local. No upstream services. |
| Optional integrations | Third-party weather, AI connections, MCP, dictation downloads, extensions and user-created links have independent network surfaces. Cloud sync lacks an entitlement in this build. Keep optional services separate from private search. Verify actual traffic before calling the entire app offline. |
| Extensions | Preserve the native extension host and its trust checks. Check compatibility per extension. This revision does not establish universal Raycast extension support. Never accept upstream signing identities by default. |
| Deep Digger | Reproduce desired behavior using public native APIs and independent local models. Treat DigUp as optional research. It is not a dependency. |

## Implementation sequence

### 1. Independent launcher and first video matches

**Hardened in source.** Fresh profiles start with File Search off and an **empty** scope list (`[]`) instead of implicitly seeding `~`, while explicitly saved `["~"]` or `[]` choices remain honored. Scopes and exclusions stay editable while File Search is off; policy is applied before activation on startup and backup restore; changing roots, exclusions, hidden visibility, or access immediately drops stale in-memory results, recents, scenes, and disk snapshots; and builds stage into unique temporary snapshot files before atomic commit. Ordinary readable folders work without blanket Full Disk Access, while macOS-protected folders still need permission or Full Disk Access. Previews now share the same local-only, reference-restricted `AVURLAsset` validation and dataless-file read guards as `ScenePlayback`.

`Modules/SceneSearch` samples oriented frames, extracts visible text and image labels using Vision, and ranks records. It uses one sample per second by default, widening the interval above 1,800 samples. iFinder seeks to the actual decoded frame timestamp. In the generated `Private/SceneDemo/ThreeScenes.mp4` check, a title appeared at 2,500 ms, its bucket started at 2,000 ms, and the chosen playback timestamp was 2,500 ms.

**Remaining release check.** Rebuild `build/iFinder Dev.app` (or run Xcode), test onboarding and permissions in an isolated GUI session, verify live playback seek and Escape behavior, compare compact/expanded modes in light/dark appearances, and inspect runtime traffic offline.

### 2. Content search across selected folders

**Core engine implemented in source (`Sources/FileIndexing/Content/`).** Added `ContentIndexStore` (SQLite3 + FTS5 + WAL + schema versioning + normalized Float32 vector table), `ContentExtractor` (bounded text chunks excluding code with line and byte offsets, PDFKit pages with scanned-page Vision OCR fallback, and ImageIO/Vision image OCR, with dataless/symlink/package/binary/size guards), and `ContentIndexCoordinator` (bounded batches, pause/resume, thermal/Low Power Mode backoff, `(device, inode)` rename relocation, duplicate-free interrupted `.pending` recovery, policy/prefix purge, and privacy-safe aggregate stats). `FileSearchResult.Moment`, `FileSearchList`, `FileSearchPreview`, `PDFSurface`/`PDFPageViewer`, `FileSearchSession`, and `FileSearchCoordinator` now render match source badges (`p. N`, `L N`, `OCR`, `MM:SS`) and open matched PDF pages inside iFinder.

**Current integration.** The settings, diagnostics, model controls and persistent video index are present. Verify updates during a long scan, pause and retry, removal of stale data after scope changes and performance under battery and thermal constraints. Check live sources and test evidence before adding another implementation.

### 3. EmbeddingGemma 2 and precise scene retrieval

Use [Google’s EmbeddingGemma 2 model card](https://huggingface.co/google/embeddinggemma-2) as the reference for local inference. Compared with the [original text model](https://huggingface.co/google/embeddinggemma-300m), the new model supports text, image, video and audio in one vector space. The [release notes](https://blog.google/innovation-and-ai/technology/developers-tools/embeddinggemma-2/) report broadly similar multilingual text scores and stronger code retrieval. This is a model choice, not a measured speed or quality claim for this Mac.

1. Validate a local Apple silicon runtime with the official preprocessing and retrieval prompts. Compare vectors and top results to a pinned reference checkpoint on synthetic inputs. Start with text and vision, load audio only when requested. Support owner-supplied model files, verify the revision and hash, and keep weights out of Git.
2. Store normalized visual vectors once at indexing time. Pair them with the file revision, actual frame timestamp, sampling interval, model revision, dimension and preprocessing version. Use a single query embedding per search. The integrated service uses stored visual vectors. Measure retrieval against held-out positives and negatives before claiming general accuracy.
3. Fuse filename, full-text, OCR and semantic results. Preserve exact app and command hits, avoid duplicate file rows, cancel stale queries and expose more moments on demand. Treat speech transcripts as a separate source for quotations. A video-level vector alone cannot identify an exact moment.
4. Refine likely timestamps with denser frame samples and short multi-frame windows. Benchmark scene retrieval on unseen captions, uncaptioned actions, similar clips, rotated media and speech. Track top-five accuracy, median seek error, misses and memory. Invalidate incompatible vectors on model changes without interrupting filename search.

### 4. Touch ID vault

Manual moves target Private Vault. Smart Scanner sends reviewed selections to Hidden by default. Support switching destinations, named batches, original locations and the PV and PVH shortcuts followed by a space. Both views share a vault key. A move, unlike an in-place lock, removes the source after staging and catalog publication. Use only disposable fixtures until recovery is verified.

Use native Keychain and LocalAuthentication for access to a vault key, authenticated encryption for content and metadata, and a tested recovery flow. Stage an encrypted copy, verify decryption and integrity, then offer removal of the original with explicit user approval. Exclude the vault from all indexes. Purge prior search records, OCR, vectors, previews, recent items and thumbnails. Re-lock on sleep, timeout and manual lock. See [Apple’s Keychain and Touch ID documentation](https://developer.apple.com/documentation/localauthentication/accessing-keychain-items-with-face-id-or-touch-id).

**Acceptance.** Prove import, Finder isolation, restore, recovery after biometric changes, duplicate filenames, canceled operations, disk-full behavior and crash recovery with disposable fixtures. No user files enter the vault before those checks pass.

### 5. Native appearance and tools

Evaluate the palette's glass and tint in both layouts with reduced transparency and motion. Keep web completions, quota-backed video search, public IP and Homebrew lookup opt-in. Preserve direct browser actions, safe package tokens and process confirmation. Verify QR output, timer expiration and the keyboard settings fallback on hardware. Full Google page results need a permitted provider. Direct backlight write support remains unresolved.

### 6. Owner-managed releases

The owner made the source repository public. Keep the owner repository as the only remote. Keep personal chats, machine settings, credentials, downloaded models and generated products outside version control. Keep source acknowledgments intact. Choose a stable owner signing identity before daily use. Produce a versioned local app, verify its helpers and signature, and retain a previous build for rollback. No background updater is required.

## 0.3.1 build 4 progress · 28 December 2026

The local release includes persistent search and video sampling updates, Vault recovery and Scanner changes, launcher utilities, daily exchange rates, revised launcher glass and Settings, Hyper Key event checks, a Suggestions shortcut, and a clearer Apple Intelligence Tab action. The Vault preview still needs the recovery checks above.

The signed local bundle passed verification for its helpers, resources and nine localizations. The final focused regression run passed 518 tests in 34 suites. Earlier full-suite results cover an earlier revision. Live checks included the launcher and Settings in light and dark, currency conversion with a disposable cache, Suggestions off and on, a Quick AI answer, and File Search via the simulated Caps Lock mapping. Physical keyboard checks and sequential pasting into a disposable document remain open.

## Proposed standalone Swift and Blood search benchmark

**Planning only.** Keep Swift in production. No Blood dependency, toolchain installation, application change or measured speedup is part of this release.

1. Use a temporary directory outside the checkout. Export the committed Swift search sources and their dependencies. Build the existing filename search in Release mode and an equivalent optimized Blood implementation separately. Record the commit, both compiler versions, flags, macOS, chip, memory and power mode.
2. Generate identical seeded sets of 10,000, 100,000 and 1,000,000 synthetic paths. Include duplicate names, mixed case, accents, non-Latin scripts and deep folders. Exercise exact, prefix, fuzzy, typo and no-match queries. Keep personal files, the live index and credentials out of the experiment.
3. Check the same top results, ordering, tie breaks and limits before comparing times. Report any differences separately. A different ranking algorithm is a search quality experiment. Compare content search separately from filename matching.
4. Time index construction, first query and warm searches separately. Alternate implementations, warm up both and use at least 30 measured repetitions per workload. Report median and 95th-percentile latency, peak resident memory, CPU time and the ratio of Swift time to Blood time. Include fixture generation and process startup only in separately labeled measurements.
5. Preserve raw timings and reproduction steps outside the app. Consider further evaluation only if the improvement is repeatable on representative workloads without loss of result quality. Include integration overhead and maintenance cost in any later adoption decision.
