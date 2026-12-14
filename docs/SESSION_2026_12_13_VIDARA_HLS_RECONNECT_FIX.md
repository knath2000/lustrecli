# 2026-12-13 — Vidara HLS ffmpeg reconnect loop and `.woff` segment handling

## Problem

A Vidara 720p download (`Gattouz0 Fucked A Colombian Girl Video Leaked`,
`https://vidara.so/v/OnbAFXdsP0ALQ`) repeatedly entered the Agent's ffmpeg HLS
materializer, produced no progress, and after three 90-second stall attempts
fell back to the URLSession segment downloader. The URLSession path worked but
ran at roughly 0.7–1 MB/s; the same source restarted on URLSession at 1–10% and
took tens of minutes.

The ffmpeg attempts also left no `*.mp4.part` file because ffmpeg never reached
the first segment.

## Diagnosis

The live manifest was healthy:

```text
HTTP/2 200
content-type: application/vnd.apple.mpegurl
1009 segments, VOD (#EXT-X-ENDLIST)
playlist size: 211,054 bytes
segment URLs: seg_1280x720_000.woff … seg_1280x720_1008.woff
```

The `.woff` files are MPEG-TS data (`ffprobe`: `format_name=mpegts`, H.264 +
AAC), not fonts. Two separate issues were involved:

1. **`.woff` is not in ffmpeg's default segment allow-list.** With default HLS
   settings ffmpeg fails immediately with:

   ```text
   URL .../seg_1280x720_000.woff ... is not in allowed_segment_extensions
   ```

   The Vidara path already sets `-extension_picky 0`, which permits the
   extension/content mismatch. Adding `woff` to `allowed_segment_extensions`
   alone does **not** satisfy ffmpeg's format-vs-extension check, so the
   `extension_picky 0` flag must stay.

2. **`-reconnect_streamed 1` caused an infinite reconnect loop.** On the VOD
   manifest ffmpeg reads the 211,054-byte playlist, reaches EOF, and logs:

   ```text
   [https @ ...] Will reconnect at 211054 in 0 second(s), error=End of file.
   ```

   It then reconnects to the playlist instead of starting segment downloads.
   `FFmpegProgressCapture` sees no `progress=` output for 90 seconds, reports
   `HLSMaterializationError.stalled`, and `materialize` retries three times
   before `AgentService` falls back to `URLSessionHLSMaterializer`.

`-reconnect_streamed` is intended for continuous live streams. HLS handles
segment retries itself, and `-reconnect 1` already covers transient network
errors without treating a clean manifest EOF as a disconnect.

### Reproduction

Using the same playlist and exact current arguments:

| Test | Result |
|---|---|
| Default allow-list, default picky | fails immediately with `is not in allowed_segment_extensions` |
| Agent allow-list + `-extension_picky 0` + `-reconnect_streamed 1` | hangs at `Will reconnect at 211054 ... End of file` |
| Same arguments with `-reconnect_streamed 0` | exits 0 in ~3.6 s, reads 720p H.264/AAC (duration 02:20:08.88) |
| `-reconnect 1` without `-reconnect_streamed` | exits 0 |
| Add `woff` to both allow-lists but keep picky default | still fails the format/extension check |

## Fix

`Sources/LustreAgent/FFmpegHLSMaterializer.swift`:

- Changed `-reconnect_streamed 1` to `-reconnect_streamed 0` for HLS
  materialization. Kept `-reconnect 1`, `-reconnect_delay_max`,
  `-reconnect_max_retries`, and `-reconnect_delay_total_max` for transient
  connection failures.
- Kept `-extension_picky 0` for Vidara.
- Added `woff` alongside `woff2` in Vidara's `-allowed_segment_extensions` list
  for explicit coverage and future-proofing.
- Added comments explaining both the extension mismatch and the VOD reconnect
  behavior.

## Tests

`Tests/LustreCoreTests/FFmpegHLSMaterializerTests.swift`:

- Asserts `-reconnect_streamed` is `0` in the generated arguments.
- Asserts Vidara allows both `woff` and `woff2`.
- Added `testVidaraDoesNotUseStreamReconnectForVODPlaylists`.
- Existing non-Vidara provider checks remain: LuluStream stays on its URLSession
  path and does not receive Vidara-specific extension relaxation.

Validation:

```text
swift test --filter FFmpegHLSMaterializerTests
Executed 6 tests, with 0 failures
swift build -c release
Build complete!
```

## Deployment and live verification

The rebuilt release was installed into the local Runtime 23 and the app's
embedded `LustreAgentRuntime` after confirming there were no active jobs.
Launchd initially rejected the replaced binary with
`OS_REASON_CODESIGNING`; a `launchctl bootout` + `bootstrap` refreshed the
cached code requirement, after which the Agent started normally.

Health after restart:

```json
{"status":"ok","runtimeVersion":"23","databaseReady":true,"activeJobs":0}
```

A temporary job for the same Vidara source was queued through the Agent:

- ffmpeg PID appeared with `-reconnect_streamed 0` and `woff,woff2`.
- After 20 seconds: 76,283,952 bytes of 1,671,940,677 (~4.6%), no fallback.
- At cancellation: 105,381,936 bytes; the running partial file grew by
  27.8 MB in 5 seconds (~5.5 MB/s).
- The test job was cancelled and deleted through `DELETE /v1/jobs/:id`; the
  partial file was removed.

The user then restarted the real Gattouz0 download: it used ffmpeg PID 15198,
with `-reconnect_streamed 0`, and the `.part` file reached 123.7 MB / 1.69 GB
(7.3%) in about 30 seconds. No new URLSession fallback was logged.

## Backups and release notes

- Runtime backups: `Runtime/23/*.bak-20261213201328`.
- App bundle runtime backups: `.../LustreStudio.app/Contents/Resources/LustreAgentRuntime/*.bak-20261213201328`.
- The source commit for this fix is the revision the app should pin for the next
  build.
- Runtime 23 still reports version 23; existing installations need either the
  patched runtime or a future app build-number bump to receive the binary
  through the normal install/repair path.

## Follow-up

- Surface the bounded ffmpeg stderr capture in the job/error log (redacting
  signed tokens). It currently discards the output that would have shown both
  `Will reconnect at ... error=End of file` and the `.woff` allow-list failure.
- Classify known stderr patterns as fast failures instead of spending three
  90-second attempts before falling back.
