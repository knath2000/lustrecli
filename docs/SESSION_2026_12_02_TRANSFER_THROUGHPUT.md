# 2026-12-02 — Transfer throughput: parallel ranges and HLS concurrency

This session diagnosed why several direct-media downloads sat near a hard ~0.5 MB/s plateau while PornHub/yt-dlp downloads reached 7–26 MB/s, then replaced the fixed range fan-out with a dynamic chunk scheduler and added bounded concurrency to the remaining HLS paths. The changes are deployed on the local Runtime 17 Agent and the feature flag is enabled there.

## Outcome

- **Direct media (MixDrop-style hosts):** live test moved 77 MB in 8 s and 243 MB in 20 s (~10–14 MB/s) after the change. The same source family previously plateaued at ~0.49–0.51 MB/s per download.
- **StreamCash HLS:** smoke test logged `workers=3`, reported ~4.3 MB/s mid-transfer, and materialized 79.5 MB. The old sequential path measured ~1.2–1.6 MB/s.
- **LuluStream HLS:** stays sequential because its CDN returns 429 for concurrent segment requests, but decryption now happens inline during download, removing the previous second full pass over every segment file.
- **Vidara/PMVHaven/other ffmpeg HLS:** ffmpeg is now passed `-http_multiple 1 -http_persistent 1` so its HLS demuxer can use more than one HTTP connection.
- **PornHub/yt-dlp:** untouched; it was already the fastest path.

## Measurement setup

The target was an AllPornStream post that resolved to a MixDrop media URL on `q2dgt5pce.mxcontent.net`, 557,327,953 bytes. A HEAD request returned `200 OK`, `Accept-Ranges: bytes`, `Content-Type: video/mp4`, and HTTP/1.1. The benchmark used separate `Range: bytes=…` requests with 4–8 MB per worker, a fresh ephemeral `URLSession` per connection, the resolved Referer/User-Agent headers, and `URLSessionTaskMetrics` to record the negotiated protocol. The harness was temporary (`/tmp/rangebench.swift`) and is not part of the repository.

### Measured throughput

| Connections | Observed aggregate |
|---|---|
| 1 | ~1.7–3.3 MB/s |
| 2 | ~3.4–5.6 MB/s (one trial was ~1.3 MB/s) |
| 4 independent | ~6.4–9.7 MB/s, with occasional slow-edge trials (~2.8 MB/s) |
| 8 independent | 3.0–13.8 MB/s |

All connections negotiated **HTTP/1.1**, not HTTP/2. Per-worker rates varied widely on the same trial: e.g. 2.5–3.2 MB/s on fast connections versus 0.6–0.7 MB/s on slow ones. Sequential single-range trials from the same offset stayed in a ~1.7–3.3 MB/s band, so the slow workers were not tied to particular byte ranges.

### Historical baseline

| Path | Observed |
|---|---|
| PornHub via yt-dlp | 7–26 MB/s |
| AllPornStream → MixDrop/StreamTape direct | repeated ~0.49–0.51 MB/s plateau |
| StreamCash HLS (sequential) | ~1.21–1.64 MB/s |
| lplaygo/LuluStream HLS (sequential) | ~0.94–1.17 MB/s |

This is a CDN-side per-connection throttle, not local CPU, disk, or internet capacity.

## Implementation

### `Sources/LustreAgent/ParallelRangeDownloader.swift`

The previous implementation split the whole file into `maxStreams` equal ranges (for a 500 MB file and eight streams, ~62 MB each). One slow connection therefore became the download's tail latency. It also zero-filled the whole partial file before starting and counted retried bytes twice.

Changes:

- **Dynamic chunk queue.** The file is split into `chunkSize` chunks (caller currently passes 8 MB). Each worker pulls the next chunk; fast workers naturally take more work.
- **One session per worker.** Each worker owns an ephemeral `URLSession` with one allowed connection, so workers do not collapse onto a shared HTTP/1.1 pool and slow connections can be replaced independently.
- **Slow-edge recycling.** After each chunk, a worker compares its rate with the best observed chunk rate. If the chunk rate is below `max(0.35 MB/s, 35% of best)` and work remains, that connection is invalidated and replaced for the next chunk. This directly targets the 0.6–0.7 MB/s edge behavior.
- **Sparse preallocation.** `FileHandle.truncate(atOffset:)` replaces the old loop that wrote zeros for the entire file before the network started.
- **Retry-safe progress.** A per-chunk maximum-bytes box prevents a failed/retried chunk from double-counting progress. Progress is forced once per completed chunk.
- **Safer probing and fallback.**
  - HEAD failure falls back to single-stream instead of failing the job.
  - `Accept-Ranges` is checked before the one-byte range probe.
  - The range probe no longer buffers a full response if a server ignores `Range`.
  - A mid-download `200` response (server ignored Range or If-Range detected a changed file) aborts the fan-out and restarts single-stream from byte zero rather than writing at a bad offset.
  - Servers without range support automatically use the existing single-stream path.
- **1 MB write buffer** in range workers instead of 64 KB; single-stream keeps its 64 KB buffering for compatibility and smooth progress.
- **If-Range ETag quoting** is normalized.

The feature flag remains `downloadParallelRangeEnabled` (default false), with `downloadMaxStreamsPerJob` (default 8). The local test machine is configured to `true` and `4`.

### `Sources/LustreAgent/URLSessionHLSMaterializer.swift`

- Segment fetching now uses a bounded work queue rather than a strict `for` loop.
- Concurrency is provider-aware:
  - StreamCash: **3 workers**
  - LuluStream: **1 worker** because `*.tnmr.org` returns 429 for concurrent segment fetches
  - Other URLSession HLS: 2 workers
- AES-128 decryption happens in the worker before the segment is written. The old flow downloaded every segment, then read/decrypted/wrote every segment in a second pass.
- Segment files are written by stable index, so out-of-order completion cannot scramble the concat order.
- Progress uses cumulative bytes from a locked box and extrapolates total size from completed segments.

`URLSession.shared` still enforces the process-wide per-host connection pool, so three concurrent StreamCash jobs share the host’s connection budget instead of each opening an unbounded number of sockets.

### `Sources/LustreAgent/FFmpegHLSMaterializer.swift`

Added before `-i`:

```text
-http_multiple 1 -http_persistent 1
```

This gives the ffmpeg HLS demuxer permission to use multiple HTTP connections for Vidara/PMVHaven-style HLS. Existing reconnect, read-timeout, stall, and post-processing guards remain unchanged.

### Tests

- `Tests/LustreCoreTests/ParallelRangeEndToEndTests.swift` now uses a 4 MB fixture, 1 MB chunks, four workers, a SIGPIPE-ignoring fixture server, and a partial-write-safe response loop. This exercises the real multi-worker path rather than falling through to single-stream.
- `swift build --product lustre-agent` and `swift build -c release` pass.
- `swift test --filter ParallelRange`: **8/8 pass**.
- `swift test --filter FFmpegHLSMaterializer`: **5/5 pass**.

## Deployment and live validation

- Config written to `~/Library/Application Support/LustreStudioAgent/agent_config.json`:
  ```json
  {
    "downloadBenchEnabled": false,
    "downloadMaxStreamsPerJob": 4,
    "downloadParallelRangeEnabled": true,
    "downloadResumeTTLHours": 72
  }
  ```
- Runtime 17 was backed up before each swap:
  - `Runtime/17.backup-20261202-115447`
  - `Runtime/17.backup-20261202-130153`
- Latest release binaries and `LustreAgent_LustreAgent.bundle` were copied into `Runtime/17` and the LaunchAgent was restarted with `launchctl kickstart -k gui/501/com.pmvdl.lustre-agent`.
- Final health: `{"status":"ok","databaseReady":true,"activeJobs":0,"runtimeVersion":"17"}`; live Agent PID `2637`.
- Installed binary hash matched the release build:
  `8d6433b358a55261e49a3de6337cfcad36ad3cba4fd66f52822b57040743b85b`
- One launchd attempt reported `OS_REASON_CODESIGNING` while the new binary was already validly ad-hoc/linker-signed; a subsequent launch succeeded. The LaunchAgent now shows `state = running`.
- A temporary MixDrop job logged the new chunk fan-out and `recycled slow connection after 1.15 MB/s chunk`; it reached 77 MB at 8 s and 243 MB at 20 s. The job was cancelled, deleted with `DELETE /v1/jobs/:id`, and its temp folder removed.
- A temporary StreamCash job logged `segments=133 keys=0 encrypted=false workers=3`, reported ~4.3 MB/s, and completed at 79.5 MB. It was also deleted with its temp folder.

## Provider coverage

| Provider | Path | New behaviour |
|---|---|---|
| MixDrop / mxcontent | Direct MP4 | Dynamic range chunks; live-tested |
| DoodStream / Playmogo | Direct CloudAta | Dynamic range chunks when the CDN returns 206; automatic single-stream fallback |
| StreamTape | Direct | Same as Dood: range support decides |
| AllPornStream | MixDrop/Dood/StreamTape/MyDaddy | Direct candidates use range chunks; HLS candidates use HLS path |
| StreamCash | HLS | 3 concurrent segment workers, inline decrypt |
| LuluStream | HLS | Sequential segment fetch, inline decrypt only |
| Vidara | HLS via ffmpeg | `-http_multiple 1 -http_persistent 1` |
| PMVHaven | MP4 or HLS | MP4 uses range chunks; HLS uses ffmpeg multi-connection |
| PornHub | yt-dlp | Unchanged; already 7–26 MB/s |

## Eporner fast path (deployed 2026-12-02)

Eporner previously had no native resolver on either side:

1. The app's `YtDlpExtractor` ran yt-dlp metadata to produce `720p MP4`-style qualities.
2. The agent's `DirectExtractor` fell through to `GenericYtDlp`, running yt-dlp metadata a second time.
3. `AgentService` then materialized with yt-dlp, so Eporner never used the range scheduler or the URLSession HLS workers.

That path was also slow in practice: active Eporner jobs were observed around 0.12–0.25 MB/s while reporting `Materializing media`.

Implemented in source:

- `ProviderKind.eporner` and the app's `LustreAgentProvider.identifier` mapping for `eporner.com`.
- `LustreAgentAssistedResolution.epornerResolved(...)` in the app. It accepts only an Eporner source page plus a media-shaped HTTPS URL (`.mp4`/`.m3u8` or equivalent), never the page URL itself.
- Home batch/quality downloads, Feed downloads, and `DownloadJobRunner.enqueueAgent` now pass that assisted resolution.
- The Agent therefore receives Eporner as an assisted resolution:
  - Direct media → dynamic range chunks.
  - HLS → URLSession HLS, with Eporner added to three-worker concurrency.
- **Expiry fallback:** if an assisted download fails, `AgentService` clears `assistedResolution`, requeues the job once, logs `Assisted media expired or was rejected; re-resolving source page.`, and resolves through generic yt-dlp. A second failure follows the normal failure path.
- Generic yt-dlp materialization now passes `--concurrent-fragments 4` for fragmented formats. PornHub yt-dlp arguments are unchanged.
- The native Eporner page resolver was not added; the app's yt-dlp resolution remains the fast-path entry. A watchlist batch still uses the generic resolve-only path because it does not pre-resolve in the app.

Validation:

- Agent debug + release builds pass.
- `AgentServiceTests/testAssistedMediaFailureReResolvesOnceAndCompletes` passes.
- `GenericYtDlpTests` pass, including the `--concurrent-fragments` assertion.
- App Debug build passes; `LustreAgentEpornerTests` 4/4 pass.
- Deployed after the queue drained: Runtime 17 backed up to `Runtime/17.backup-20261202-135729`, latest release installed (sha256 `e3811865c489f9a8e4e1b142ca51db5fb90a8d0f9f4d56d276832629587dcf80`), LaunchAgent restarted with `launchctl kickstart -k`, and health reports `runtimeVersion 17`, `status ok`, `activeJobs 0`. Live Agent PID is `6050`. `/Applications/LustreStudio.app` was replaced with the new app build (2.2.7, build 17) and launched once to verify it connects to the Agent.

## Remaining work

- **LuluStream network concurrency:** still sequential by design. A future adaptive policy could start at 1, briefly try 2, and permanently fall back to 1 on a 429. Needs a live test before shipping.
- **Global per-host budget:** direct downloads currently use up to `3 jobs × 4 streams = 12` connections; HLS relies on the shared URLSession six-connection cap. A host-aware governor would make aggregate concurrency explicit and configurable.
- **Vidara/PMVHaven ffmpeg throughput:** the new flags compile and tests pass, but a live Vidara/PMVHaven HLS comparison has not been recorded yet.
- **Benchmark harness:** `lustre bench <url> [concurrency]` still makes only one request; its `concurrency` argument changes the connection cap but does not fan out ranges. The temporary `/tmp` harness is not checked in. A future `lustre bench --ranges N` should be added if more host comparisons are needed.
- **Repository/packaging state:** the Agent changes are currently uncommitted in the `pmvhavencli` working tree. The app pin still points at `de4a8a9`. A release app/DMG containing these Agent binaries requires committing the Agent work, updating `LUSTRECLI_REVISION`, and rebuilding the app.
- **App artifact:** the local `/Applications/LustreStudio.app` is the app build with Force Start; it does not embed the new Agent runtime. The running Runtime 17 Agent is managed separately.

## Operational notes

- Inspect config:
  ```bash
  /path/to/pmvhavencli/.build/release/lustre config
  ```
- Disable parallel ranges:
  ```bash
  lustre config set download.parallelRangeEnabled false
  ```
- Set stream count:
  ```bash
  lustre config set download.maxStreamsPerJob 4
  ```
- Agent errors/log:
  ```bash
  tail -f "$HOME/Library/Application Support/LustreStudioAgent/Logs/agent-error.log"
  ```
- Expect log lines:
  - `Range fan-out: N chunks of 8 MB with 4 connections.`
  - `recycled slow connection after X MB/s chunk`
  - `URLSessionHLS: segments=… workers=3`
  - `URLSessionHLS: downloaded … segments`
- Keep Runtime backups until the new runtime has survived a real batch of downloads.