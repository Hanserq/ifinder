# SceneSearch

Standalone offline Swift 6.4 library package providing local video scene indexing and search for iFinder on macOS 26 and later. No external dependencies, network access, or persistent storage are used; the caller owns file discovery, permissions, index persistence, and playback.

## Environment & Versions

- Swift toolchain: `Apple Swift version 6.4.4 (swiftlang-6.4.4.3.6 clang-2100.5.3.3)`
- Host OS: `macOS 27.3.1 (26C91)`, target `arm64-apple-macosx27.3.0`
- SDK: `MacOSX.sdk` version `27.3` (Command Line Tools; `platforms: [.macOS(.v26)]`)
- Swift Testing library version: `2503`

## Contract

`SceneSearch` exports the exact required launcher signatures:

- `public struct SceneRecord: Codable, Sendable, Equatable` (`startMS`, `endMS`, `text`, `labels`, plus public `init`)
- `public struct SceneHit: Sendable, Equatable` (`startMS`, `endMS`, `score`, `excerpt`, plus public `init`)
- `public actor SceneEngine` (`public init()`, `public func index(video: URL) async throws -> [SceneRecord]`, `public func search(_ query: String, in records: [SceneRecord], limit: Int) async throws -> [SceneHit]`)

Additive APIs kept alongside the contract:

- `SceneEngine.init(configuration:embedder:)` — tunes sampling/thresholds and injects a `SceneEmbeddingModel`.
- `SceneEngine.indexDetailed(video:)` — returns `SceneIndexResult` (`records`, `sampling: SceneSamplingReport`, `embeddings: [SceneEmbedding]`).
- `SceneEmbeddingModel` — injectable protocol for a future local text and visual embedding model (`embed(text:)` and optional `embed(image:)`).

## Sampling Strategy & Precision

- Default `sampleIntervalMS`: `1000` ms (1 frame per second)
- Default `maxSamples`: `1800` frames per video (covers up to 30 minutes at 1 s; longer videos widen `effectiveSampleIntervalMS` via ceiling division to stay bounded)
- Default `maxFrameDimension`: `1280` px (aspect-preserving cap via `AVAssetImageGenerator.maximumSize`)
- Frame orientation: `AVAssetImageGenerator.appliesPreferredTrackTransform = true`
- Time tolerance: `requestedTimeToleranceBefore = .zero`, `requestedTimeToleranceAfter = .zero`
- Frame extraction: sequential `generator.image(at:)` off the main actor; each `CGImage` is consumed and released before decoding the next frame.
- Interval layout: contiguous, non-overlapping, end-exclusive buckets `[startMS, endMS)` covering `[0, durationMS)` with `durationMS` floored to integer milliseconds. The final bucket captures any trailing partial interval (for example `[6000, 6500)` on a 6.5 s clip).
- Precision reporting: `SceneSamplingReport` records `requestedSampleIntervalMS`, `effectiveSampleIntervalMS`, `sampleCount`, `maxPresentationOffsetMS` (max `|actualMS - requestedMS|` across frames), `estimatedPrecisionMS` (`ceil(effectiveSampleIntervalMS / 2) + maxPresentationOffsetMS`), and `wasBoundedByMaxSamples`.

## What the Baseline Can Recognize

- **On-screen text (Vision `RecognizeTextRequest`, `.accurate`, language correction + automatic language detection):** legible titles, subtitles, slides, signs, labels, UI text, and captions visible in sampled frames with confidence `>= 0.30`, deduplicated case/diacritic-insensitively in reading order.
- **Visual classification labels (Vision `ClassifyImageRequest`):** coarse whole-frame ImageNet-style taxonomy identifiers (for example objects, environments, scenes, or documents) with confidence `>= 0.25`, capped at `8` labels per frame.
- **Orientation:** rotated or flipped video tracks described by `preferredTransform`.
- **Ranking:** case- and diacritic-insensitive lexical matching with prefix matching (`>= 3` characters) across `text` and `labels`. Exact phrase matches in text outrank unordered text matches, which outrank label-only matches, which outrank partial token matches. Adjacent/overlapping matching intervals merge; disjoint moments remain distinct. Scores are clamped to `0...1` with deterministic tie-breaking (`score DESC`, `startMS ASC`, `endMS ASC`, `excerpt ASC`).
- **Semantic seam:** when a `SceneEmbeddingModel` is injected, cosine similarity (clamped to `0...1`) blends with lexical scoring (`embeddingWeight = 0.45`, `minimumSemanticScore = 0.50` for zero-lexical matches). Non-finite, empty, zero, or mismatched-dimension vectors safely fall back to lexical scoring.

## Known Limitations

- **No audio or speech recognition:** spoken dialogue, music, and sound effects are not indexed.
- **No action, motion, or temporal understanding:** frame-by-frame analysis cannot distinguish verbs/events (for example "opening a door" vs "closing a door") or brief moments shorter than the sample interval that fall between bucket midpoints.
- **No fine-grained semantic matching without an injected model:** default ranking is lexical over Vision OCR text and `ClassifyImageRequest` identifiers, so synonyms or free-form visual descriptions outside Vision's taxonomy will not match until a local `SceneEmbeddingModel` is provided.
- **OCR limits:** heavily stylized, blurred, tiny, low-contrast, or occluded text may fall below `minimumTextConfidence` (`0.30`) or be misread.
- **Long-video precision decay:** videos exceeding `maxSamples * sampleIntervalMS` (30 minutes at defaults) widen `effectiveSampleIntervalMS` to stay bounded.
- **Non-local and external media rejected:** non-`file://` URLs, remote-host `file://` URLs, non-local volumes, undownloaded iCloud stubs, alias files, playlists (`.m3u`, `.m3u8`, `.pls`, `.xspf`, etc., including disguised headers), DRM-protected assets, and containers with external media references (`AVAssetReferenceRestrictions.forbidAll`) are rejected.
- **No persisted visual embeddings in `SceneRecord`:** the fixed launcher contract carries only `startMS`, `endMS`, `text`, and `labels`; callers must persist `SceneIndexResult.embeddings` separately if using a visual embedding model.
- **LaunchServices fallback:** in restricted sandboxes where `URLResourceKey.contentTypeKey` returns `kLSDataUnavailableErr`, playlist type checks fall back to `UTType(filenameExtension:)`, extension allow/deny list, and 512-byte header sniffing.
- **Linker warnings from CLT:** Command Line Tools emits harmless `ld: warning: search path '/Library/Developer/CommandLineTools/Developer/...' not found` messages during build; Swift compilation produced zero warnings.

## Build & Test Commands

Run from `Modules/SceneSearch/` (caches redirected into `.build/` so all build artifacts remain inside `Modules/SceneSearch/`):

```sh
# Build debug test targets
CLANG_MODULE_CACHE_PATH=$PWD/.build/module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=$PWD/.build/module-cache \
swift build --build-tests \
  --scratch-path .build \
  --cache-path .build/spm-cache \
  --config-path .build/spm-config \
  --security-path .build/spm-security \
  --disable-sandbox

# Release build
CLANG_MODULE_CACHE_PATH=$PWD/.build/module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=$PWD/.build/module-cache \
swift build -c release \
  --scratch-path .build \
  --cache-path .build/spm-cache \
  --config-path .build/spm-config \
  --security-path .build/spm-security \
  --disable-sandbox

# Run tests (AVAssetWriter H.264 encoding and Vision require macOS VideoToolbox/Vision services)
TMPDIR=$PWD/.build/tmp \
CLANG_MODULE_CACHE_PATH=$PWD/.build/module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=$PWD/.build/module-cache \
swift test --skip-build \
  --scratch-path .build \
  --cache-path .build/spm-cache \
  --config-path .build/spm-config \
  --security-path .build/spm-security \
  --disable-sandbox
```

Standard environments without a restricted terminal sandbox can run `swift test` and `swift build -c release` directly from `Modules/SceneSearch/`.

## Measured Test Outcomes

- `swift build --build-tests`: succeeded (`1.41 sec`), 0 Swift warnings.
- `swift build -c release`: succeeded (`22.08 sec`), 0 Swift warnings.
- `swift test --skip-build`: **15/15 tests passed in 2 suites (`1.013 sec`)**.
  - Inside the restricted terminal sandbox, 11/15 passed (all 8 deterministic ranking/seam tests, non-file URL, playlist rejection, and corrupt/empty/missing file tests); the 4 tests invoking `AVAssetWriter` H.264 encoding failed with `AVFoundationErrorDomain Code=-11834 "Cannot Encode"` because the sandbox blocks VideoToolbox. Running `swift test --skip-build` outside the sandbox passed all 15/15 tests.
  - Synthetic 6.5 s H.264 movie (`640x360`, `10 fps`, 3 scenes: `[0, 2500)` `"NORTHERN PINE"`, `[2500, 4500)` `"QUARTZ LANTERN"`, `[4500, 6500)` `"MAPLE BRIDGE"`):
    - Query `"QUARTZ LANTERN"` returned 1 hit: `startMS=2000`, `endMS=4000`, `score=0.85`, `excerpt="QUARTZ LANTERN"`.
    - Measured timestamp error against true scene 2 `[2500, 4500)`: `startErrorMS=500`, `endErrorMS=500`.
    - Measured frame offset & reported precision: `maxPresentationOffsetMS=50` (half of 100 ms frame duration at 10 fps), `estimatedPrecisionMS=550`.
    - Last partial interval verified: `[6000, 6500)`.
  - Rotated 90° synthetic H.264 movie (`360x640` buffer with `preferredTransform` `+pi/2`): read `ORBIT BEACON` on `[0, 1000)` and `[1000, 1500)`.
  - Visual embedding hook: invoked transiently for 3/3 sampled frames on a 2.2 s clip.
  - Cancellation: both pre-cancelled and mid-flight cancelled tasks threw `CancellationError` (including mapping `VisionError.requestCancelled` to `CancellationError`).

## Files

- `Package.swift` — Swift 6.4 package manifest for macOS 26+.
- `Sources/SceneSearch/SceneTypes.swift` — contract types, configuration, errors, sampling report, embedding seam.
- `Sources/SceneSearch/MediaValidator.swift` — URL, local-only, playlist, readability, offline `AVURLAsset`, and duration validation.
- `Sources/SceneSearch/FrameSampler.swift` — bounded incremental `AVAssetImageGenerator` sampler and cancellation handler.
- `Sources/SceneSearch/VisionFrameAnalyzer.swift` — `RecognizeTextRequest` and `ClassifyImageRequest` wrapper.
- `Sources/SceneSearch/SceneRanker.swift` — deterministic tokenization, scoring, embedding blend, adjacent merging, tie-breaking, and excerpt builder.
- `Sources/SceneSearch/SceneEngine.swift` — public `SceneEngine` actor.
- `Tests/SceneSearchTests/SyntheticMovieBuilder.swift` — `AVAssetWriter` + CoreText synthetic video generator.
- `Tests/SceneSearchTests/SceneRankingTests.swift` — deterministic Vision-independent ranking and seam tests.
- `Tests/SceneSearchTests/SceneEngineIntegrationTests.swift` — end-to-end indexing, timestamp error, orientation, cancellation, and rejection tests.
- `README.md` — this document.

## Launcher integration

The launcher uses the optional `SceneRecord.sampleMS` to seek to the frame AVFoundation actually decoded. The interval start remains available for ranking. In the synthetic title test the new playback target was 2,500 ms. The matching interval began at 2,000 ms. This verifies the test case, while scene boundary precision on other videos still depends on sampling.
