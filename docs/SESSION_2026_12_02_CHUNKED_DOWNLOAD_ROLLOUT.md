# 2026-12-02 — Chunked-download rollout: adaptive HLS concurrency, per-host governor, range observations

This session generalises the parallel-range scheduler so more providers and resolvers can use it
without changing the download engine or the behavior of providers that already work.

## Goals

1. Let the range scheduler carry more provider traffic (the assisted-resolution seam).
2. Make the HLS segment fan-out adaptive instead of a hardcoded per-provider switch.
3. Add a process-wide per-host connection budget so many concurrent jobs cannot oversubscribe a CDN.
4. Record byte-range capability per host so the scheduler can remember what a CDN supports.

## What changed

### Configuration (`Sources/LustreCore/AgentConfiguration.swift`)

- Added `downloadMaxConnectionsPerHost` (default `0` = unlimited, clamped `0...64`).
- Added `hlsAdaptiveConcurrencyEnabled` (default `true`).
- `init(from:)` now decodes field-by-field with `decodeIfPresent`, so an existing
  `agent_config.json` that predates the new keys keeps its settings instead of failing to decode
  and silently resetting to `.default` (which would flip `downloadParallelRangeEnabled` off).

### Adaptive HLS concurrency (`Sources/LustreAgent/AdaptiveConcurrencyController.swift`)

- New actor that starts at the provider's base concurrency and permanently drops to one worker the
  first time the CDN answers `429`/`403`. Surplus workers retire on their next `acquire()` and
  exactly one keeps draining the queue, so an over-eager fan-out self-heals instead of failing.
- `URLSessionHLSMaterializer` uses the controller for its segment workers. `403` is now treated as
  retryable **only** for segment fetches (`onRateLimit != nil`); playlist/key fetches keep their
  previous immediate-failure behavior.

### Per-host connection governor (`Sources/LustreAgent/HostConnectionGovernor.swift`)

- New actor capping simultaneous connections per host across every concurrent job. Limit `0`
  disables it (legacy behavior). Waiters are resumed FIFO; setting the limit to `0` releases any
  queued waiters instead of stranding them.
- `ParallelRangeDownloader` acquires/releases a slot around each chunk; `URLSessionHLSMaterializer`
  acquires/releases around each segment network fetch (local decryption does not hold a slot).

### Range-capability observations (`Sources/LustreAgent/ProviderCDNRegistry.swift`)

- `ProviderCDNObservation` gained optional `rangeSupport: Bool?` and `observedBytesPerSecond: Double?`.
- New `observeRangeSupport(url:provider:supportsRanges:)` records the byte-range probe outcome and
  creates a row for a host that has not been seen through discovery yet. A later discovery
  observation never clears a recorded range result.
- `ParallelRangeDownloader` reports the probe result through a new `onRangeProbe` callback on
  `ParallelRangeRequest`; `AgentService` forwards it to the registry for the resolved provider.

### CLI (`Sources/lustre/main.swift`)

- `lustre config get|set download.maxConnectionsPerHost`
- `lustre config get|set hls.adaptiveConcurrencyEnabled`

## Adding a provider to the chunked path

The download engine is provider-agnostic: any `ResolvedQuality` with `mediaKind == .direct` goes
through the range scheduler when `downloadParallelRangeEnabled` is on. The downloader probes
`HEAD`/`Accept-Ranges`, requires a real `206`, and falls back to single-stream otherwise.

To bring a new resolver online safely, use the assisted-resolution seam rather than new download
code:

1. Resolve the media URL (app-side yt-dlp or a native agent resolver).
2. Hand the agent `{ mediaURL, headers, mediaKind }` via `LustreAgentAssistedResolution`.
3. The agent skips its own resolver and range-schedules direct media (or uses the HLS workers).

Rules that keep existing providers working:

- Never forward the source page URL; require a media-shaped URL.
- Keep yt-dlp as the fallback for fragmented/DASH formats that need muxing.
- Preserve the resolved `quality.headers` (Referer/User-Agent/cookies) on every range request —
  the scheduler already carries them.
- Enable per provider behind the allow-list, keep the flag default-off, and keep the
  `Range fan-out` / `recycled slow connection` / fallback log lines as the rollback signal.

## Validation

- `swift build` passes.
- New tests: `AdaptiveConcurrencyControllerTests` (4), `HostConnectionGovernorTests` (4).
- Updated tests: `AgentConfigurationTests` (legacy-decode regression guard, clamp), plus two
  `ProviderCDNRegistryTests` covering range-support recording, preservation, persistence and
  unseen-host creation.
- Existing `ParallelRange*`, `AgentHLS*`, `FFmpegHLS*`, `AgentService*`, `StaticProviderResolver*`
  suites are re-run for regressions.
