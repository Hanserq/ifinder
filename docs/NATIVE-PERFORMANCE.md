# Native search performance in iFinder 0.3.1 build 4

28 December 2026 · local release based on `4a81648` · Apple M3 · macOS 27.3.1

## Decision

Keep the app in Swift and use Accelerate for vector math. The earlier “baseline” was the existing production algorithm compiled with optimizations. The Xcode Release configuration already uses `-O`. The faster benchmark variants changed data structures and made narrower assumptions about text. This patch carries those ideas into the app with fallbacks and tests.

Blood 0.0.25 ran only in temporary comparison executables. No Blood code, runtime, toolchain or package dependency ships with iFinder. Adoption would require a repeatable 2× or greater gain over the fastest suitable native implementation of the same real operation, including data preparation, output conversion, validation and error handling. Keep all security, credentials, Vault, backup authentication, cryptography and TLS work outside that experiment.

## Implementation and compatibility

| Area | Change | Preserved behavior |
| --- | --- | --- |
| FileIndexSnapshot and FileSearchQuery | Store one-based name IDs in a compact hash table. Compare the actual bytes on collisions. Fall back to a dictionary after 32 probes. Release the table before computing masks with a byte lookup table. | Different spellings and byte sequences remain distinct. This shares repeated filename data. It never deletes duplicate files. The mapped format and event data stay compatible. |
| FileIndex | Keep the worst retained hit at the root of a bounded heap per scan chunk. | Higher scores win. Earlier row IDs win ties. Zero limit is safe. |
| SearchRelevance | Match folded printable ASCII directly as UTF-8. Keep the full Character matcher available. | Literal tiers take priority over subsequences. Offsets, word boundaries and run bonuses are preserved. Unicode and controls including CRLF use the Character path when they remain after folding. |
| ClipboardStore | Prepare a case-insensitive matcher once per scan. Use it for resident items, pins, fallback and applicable OCR text checks. | The fast path requires English, a printable ASCII needle of 1–64 bytes and printable ASCII text. Foundation handles other cases. SQLite trigram FTS, ordering, limits and storage remain in place. |
| ContentIndexStore | Use vDSP for Double conversion, sum of squares, division and conversion back to Float for indexed vectors and queries. | Reject empty, zero and non-finite vectors. Keep the existing Accelerate dot product. No embedding model or dimension change. |

## Filename measurements

Median wall time in milliseconds. Lower is faster. The three-way run rotated launch order at one million synthetic files. Peak RSS includes the whole benchmark process.

| Operation | Previous Swift | Updated Swift | Blood-assisted Swift |
| --- | ---: | ---: | ---: |
| Write snapshot from listings | 637.160 | 193.835 | 209.300 |
| Snapshot p95 | 645.639 | 201.270 | 215.771 |
| Peak RSS during build, MiB | 238.16 | 122.89 | 146.48 |
| Open mapped index | 0.259 | 0.264 | 0.272 |
| Warm query mix | 2.238 | 2.281 | 2.040 |
| Warm query p95 | 4.154 | 4.235 | 3.685 |
| One term | 2.515 | 2.583 | 2.272 |
| Two terms | 1.738 | 1.762 | 1.676 |

Updated Swift built the snapshot 3.29× as fast with 48% less peak process memory. This excludes filesystem crawling, content extraction and UI rendering. Blood assisted with bulk interning, masks, ASCII scoring and selection. Swift still mapped the file, traversed folders and handled Unicode. Blood saved about 0.24 ms per warm query versus updated Swift. There was no consistent improvement in warm filename latency over the previous release.

An independent Swift-only sweep measured snapshot medians of 5.73 → 3.23 ms at 10,000 files, 40.08 → 17.86 ms at 100,000 and 636.12 → 197.50 ms at one million. Warm query medians were 0.428 → 0.440, 1.051 → 1.061 and 2.273 → 2.264 ms respectively.

## Text matching and vector math

| Synthetic work per sample | Previous native, ms | Updated native, ms | Blood with prepared bytes, ms | Blood including packing, ms |
| --- | ---: | ---: | ---: | ---: |
| Six fuzzy queries over 10,000 candidates | 41.773 | 2.396 | 1.203 | 3.317 |
| One in-memory clipboard scan over 10,000 rows | 13.059 | 1.266 | 0.498 | 2.883 |

The benchmark uses folded printable ASCII candidates and a single English clipboard term. The new Swift paths are about 17.4× and 10.3× faster in these two workloads. The earlier 1.15 and 1.49 ms fuzzy figures used simpler prepared inputs. Here the production Swift matcher computes match geometry. The Blood trial returns scores or flags and is timed both with a packed buffer ready and with per-query conversion from separate strings. All scores and flags matched. Maintaining a persistent packed copy would change memory, synchronization and invalidation costs. These timings do not describe an entire launcher interaction or a database query.

Normalizing 4,096 seeded 768-element vectors took 3.746 → 1.862 ms with Accelerate across 13 passes. The maximum observed element difference was zero on this fixture. Other floats can round differently. The earlier independent dot-product test favored Accelerate at 0.753 ms versus 7.551 ms for Blood. The earlier normalization probe covered valid inputs only.

## Interpreting the JSON and compression results

| Trial | Native reference, ms | Other native control, ms | Blood, ms |
| --- | ---: | ---: | ---: |
| 50,000 records containing name and size | 35.212 | 2.789 | 0.819 |
| Compress 4,322,480 bytes | 132.227 | 68.014 | 22.145 |
| Decompress the system zlib stream | 3.883 | 5.976 | 2.358 |

- Both decoders read typed rows. The check consumed each size plus the UTF-8 name length. Blood was about 43× faster than Foundation JSONDecoder on this schema. The 2.789 ms Swift control only scans the exact field order and unescaped ASCII format. It cannot decode general JSON. The test omits transferring complete strings and objects back to the app. The filename store is binary and content search uses SQLite. No equivalent high-volume import was found.
- System zlib and Blood used level 6. Apple Compression used raw DEFLATE, with different framing and settings. Output sizes were 1,162,724, 1,149,012 and 1,177,127 bytes for system zlib, Blood and Apple respectively. The decoded bytes matched. The mapped index needs random access. The existing gzip reader handles bounded backup import in RaycastDecoder. There is no matching bulk compression step to replace in search. Leave the backup path alone.
- The earlier broader screen included regex, tokens, FTS, file changes, raw duplicates, mapped reads, JPEG, frames and pixel operations. A specific regex and synthetic run-length encoding showed gains without a corresponding production bottleneck. JPEG pixels differed. The current rerun focused on the changed components and the reported codec outliers. No general-purpose parser, media or storage change was justified.

## Method and validation

- The standalone index executables used Swift 6.4.4, SDK 26.5 and `-O -whole-module-optimization`. Blood 0.0.25 used arm64 release static libraries at optimization level 3. The app used the local Command Line Tools Release build with `-O`, per-file compilation and the SDK 26 compatibility define. A second Swift index run with `-no-whole-module-optimization` measured 721.08 → 202.43 ms for one million files. Warm queries measured 2.585 → 2.808 ms, then 2.497 → 2.457 ms in a further 640-sample run per version. Keep monitoring tail latency.
- Use seeded in-memory listings, six measured builds across three launches per variant and size, and three map opens. For warm search, use two warmup rounds and ten measured rounds of 16 queries per launch. Check hits and ordering for every round, including misses, typos, accented names, Japanese and folder matches. Compare final snapshot bytes from each process excluding only timestamp bytes 72 through 79. The comparisons passed. Text and codec jobs rotated four launches with one warmup and five samples each. Report medians and nearest-rank p95. The small build and open samples give limited precision. These are single-machine synthetic measurements with uncontrolled cache and power state.
- Five new regression tests cover duplicate raw names and masks, heap ordering against a full sort, fuzzy match geometry, localized clipboard fallback and vector validity. All 3,422 tests in 175 suites passed serially in 64.049 seconds using Swift Testing and scratch fixtures. Project and Info plist lint, independence, Settings search and localization checks passed. The suite used a debug test build. Full Xcode validation and interactive testing of the replaced app remain separate.
- Local evidence lives under `build/ifinder-next/perf`. The Swift sweep is in `summary.csv`, the three-way rerun in `comparison/repeat/summary.csv`, text and codecs in `comparison/summary.csv` and vector checks in `logs/vector.log`. The machine-local handover identifies the external archive of scripts and raw measurements. No personal files, real clipboard history or live index were used as benchmark inputs.

## Rollout and recovery

The staged release passed bundle identity, entitlement, helper, resource and nine-locale checks. The installed bundle passed strict recursive signature verification and matched the staged copy after atomic exchange. The local build is ad hoc signed. Version and build number are unchanged.

After a full quit and relaunch, try Option-Space, a fuzzy app query, Caps Lock-F for filename search, short and non-English clipboard queries and Caps Lock-W in a disposable text field. Check content search against an existing index. A fresh macOS permission prompt is possible after a local re-sign. Review Hyper Key status if shortcuts fail. Do not clear the index or reset privacy permissions as a routine upgrade step.

If a regression requires rollback, quit iFinder, verify the saved pre-change bundle and restore it as a complete app at the same path. Check its signature and executable digest against the local handover before relaunch. No migration is required for this change.
