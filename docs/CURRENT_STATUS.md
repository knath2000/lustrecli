# Current implementation status

Last updated: 2026-12-26

This document records the accepted behavior in the current `main` working tree, including the pieces that are intentionally still incomplete. `ARCHITECTURE.md` remains the component-level design reference; `SESSION_LOG.md` records the delivery chronology.

## Production-ready behavior in this revision

- Feed search is provider-native for PornHub, HQPorner, and AllPornStream. It does not expose unverified sort, date, duration, or view controls.

### Durable local agent

- `lustre-agent` is the persistent per-user worker. It owns SQLite jobs, fresh provider resolution, transfer execution, retries, local filesystem access, WebDAV, Keychain secrets, and the authenticated loopback API.
- LustreStudio is a first-class Agent client. Jobs created through LustreStudio, LustreCLI, or its web application share the same durable queue and are projected into LustreStudio while it is open; Agent-owned transfers continue after LustreStudio quits.
- The authenticated API supports durable `DELETE /v1/jobs/:id`. Missing job deletion returns HTTP 404, allowing clients to treat repeated removal as idempotent. LustreStudio can recreate a missing failed job from its stored durable source metadata when the user retries it.
- The listener remains fixed to `127.0.0.1:63406`; all `/v1` routes require the Keychain-backed bearer token.
- The installed per-user LaunchAgent runs Runtime 24, rebuilt from `68319a7` on 2026-12-26 with the download reliability refactor. Its listener and database health are confirmed on `127.0.0.1:63406`. The build replaced the files in `Runtime/24` because LustreStudio activates only the runtime matching its own build number and never overwrites an existing folder. The copy inside `/Applications/LustreStudio.app` is still the older build. Rebuilt unsigned runtimes may require one foreground macOS Keychain approval before launchd can reuse existing Keychain material; a replaced binary may also need a LaunchAgent bootout/bootstrap because launchd caches the previous code requirement.
- Jobs preserve source page URLs and optional exact quality labels. Signed CDN URLs are resolved again immediately before transfer and are not persisted.
- The scheduler fills the entitlement-controlled transfer slots from durable `queuePriority`, then creation time and UUID. New jobs append to the sequence; retry and resume preserve priority; Force Start remains the explicit bypass for only the selected queued job.

### Providers and feeds

- Static/direct resolution supports direct media, PMVHaven, AllPornStream, Playmogo/Dood, MixDrop, StreamTape, mydaddy.cc, LuluStream/Vidara HLS, HQPorner, OnlyFan420, and PornHub through agent-owned yt-dlp. PMVHaven resolution recognizes exact HTTPS video-page hosts, decodes current escaped media data, excludes recommendation previews by anchoring candidates to the target master-playlist directory, and preserves required CDN Referer/User-Agent headers.
- HQPorner/MyDaddy transfers treat generated CDN URLs as untrusted ephemeral candidates. Media requests use the exact trusted MyDaddy embed as Referer, and the Agent requires a bounded successful media probe before transfer. Dead candidates trigger up to three complete fresh resolutions while preserving the selected quality. Observed CDN hosts and probe outcomes are retained in the bounded atomic `provider-cdn-observations.json` registry for future provider adaptation; observation never expands URL or redirect trust.
- StreamTape extraction recognizes the provider's obfuscated link assignments, validates token redirects with HEAD and bounded range fallbacks, and accepts final media only from trusted TapeContent hosts. The August 18 AllPornStream incident was caused by an installed Agent runtime that predated this resolver repair; rebuilding and activating Runtime 11 made the exact source resolve to 1080p through `/v1/extract`.
- Vidara retains its original source page, resolves fresh stream metadata through `https://vidara.so/api/stream`, preserves its bounded browser request headers, and materializes the selected HLS variant locally. Current Vidara playlists may disguise MPEG-TS segments with `.woff` or `.woff2` names; only trusted `.vidara` resolutions add both aliases to ffmpeg's explicit segment allowlist and disable format/extension matching. HLS materialization uses `-reconnect_streamed 0` because a VOD playlist EOF must not be treated as a live-stream disconnect; `-reconnect 1` remains for transient network errors. Other HLS providers keep the default strict ffmpeg policy.
- Public HTTPS sources not recognized by the specialized resolver now fall back to an agent-owned generic yt-dlp path. The fallback is used only for `unsupportedProvider`; it cannot mask verification-required or provider-specific failures from an existing resolver. Preview output remains sanitized and bounded to safe labels/media kinds, while transfer-time resolution stores and reuses only the original source URL plus the chosen safe selector. Generic jobs never receive PornHub cookies.
- MixDrop remains Foundation-only: original host first, then the known mirror only after transport failure or unusable HTML. The resolver accepts only strict `mxcontent.net` media paths and forwards the resolved page as Referer with the Chrome user agent. The same source has been verified to resolve statically on a compatible VPN route; a home-route TLS failure occurs before HTTP and is reported as an actionable transport failure without weakening TLS.
- Feed sources include AllPornStream, HQPorner, OnlyFan420, PornHub, and—while authenticated—PornHub Subscriptions, Liked, and Favorites.
- OnlyFan420 converts its large upstream listing into stable 50-item logical pages while preserving source order and the bounded Feed acknowledgement contract.
- AllPornStream Feed reads now use an unpacked fixed-ID Chrome MV3 companion extension and the user's real Chrome session. `lustre browser install --chrome` stages the extension and a per-user native messaging manifest; `lustre browser status` reports the local installation boundary. `lustre feed verify --site allpornstream` launches the same capture path used by Cloud `feed_page`.
- The extension is restricted to exact HTTPS AllPornStream hosts and requests only native messaging, tabs, session storage, and exact host access. It extracts at most 50 normalized cards with up to four real frames each and sends metadata only—never cookies, browser storage, bearer tokens, or raw HTML. AllPornStream's per-card `data-images` JSON is authoritative; mounted media is only a fallback, so responsive `srcset` variants and actor/studio avatars cannot masquerade as additional scenes.
- Live acceptance also established the current JSON-LD boundary behavior: date-only `uploadDate` values are accepted, empty cards are skipped, and titles are NFC-normalized, stripped of Unicode control/format characters, whitespace-folded, and capped before native validation.
- Cloud AllPornStream thumbnails use the same short-lived, device-bound asset-ticket flow as other protected Feed media. The asset Worker accepts only the exact AllPornStream hosts at `/api/images`, supplies the provider referer, preserves the existing image byte/content-type/redirect limits, and never forwards credentials.
- Hover previews treat the card thumbnail as the first frame and rotate through distinct provider frames. Image-proxy URLs are canonicalized to their underlying source before deduplication. Before applying the Cloud byte cap, the agent removes preview URLs that duplicate the thumbnail; optional distinct previews are then reduced only as needed, preserving useful rotation instead of spending the last preview slot on a duplicate.
- `lustre-browser-bridge` accepts only the fixed extension origin, enforces a 256 KiB native-message ceiling, and forwards length-prefixed JSON over a mode-0600 Unix socket. The agent verifies the peer user, request identity/age/page, trusted source and asset URLs, bounds, uniqueness, and the 118,000-byte Feed acknowledgement limit.
- The regular PornHub source is session-aware: signed-in requests send the agent-only sanitized PornHub cookie header and receive the account homepage; signed-out, signing-in, and expired states use the anonymous homepage. Session-storage failure returns a static error rather than silently downgrading an asserted signed-in request.
- The separate Subscriptions, Liked, and Favorites sources always require a valid session and never fall back to anonymous pages.
- Feed thumbnails and hover videos use `/v1/feed/assets`. The proxy accepts only tightly allowlisted HTTPS provider CDN hosts, fixed non-secret Referer/User-Agent headers, safe redirects, expected image/video media types, and bounded response sizes. PornHub cookies are never forwarded to asset CDNs.
- The web feed renders WebM/MP4 previews as `<video>`, ordinary frames as `<img>`, caches successful object URLs per source URL, remembers failures, and revokes object URLs on teardown.

### PornHub authentication

- Credentials are entered only into a separate visible `lustre-auth-helper` WKWebView. Lustre Cloud, the loopback API, CLI, durable jobs, and logs never receive the username or password.
- The helper uses `WKWebsiteDataStore.nonPersistent()` and is destroyed after success, failure, cancellation, or timeout.
- Main-frame navigation is restricted to trusted HTTPS PornHub hosts. HTTPS subframes may operate only while the current top-level page is trusted HTTPS PornHub, allowing provider-controlled login/captcha internals without allowing foreign content to become the main frame. Popups, downloads, HTTP, and foreign main-frame navigation remain blocked.
- WebKit cookies are bounded at 512 raw entries, filtered to exact trusted PornHub domains, then passed through the strict persisted-cookie sanitizer. Foreign cookies cannot poison or enter the stored candidate set.
- Cookie observation and completed trusted login navigation are coalesced. The current provider flow may stall after `/front/authenticate` because `/user/premium_redirect_cookie?ajax=1` returns an empty body while provider JavaScript expects JSON. The trusted `premium_redirect` cookie is therefore a validation trigger only; it is never authentication proof.
- Successful authentication still requires a sanitized `il` session cookie and explicit `globalThis.isLoggedInUser === 1` on canonical `https://www.pornhub.com/subscriptions` within a bounded validation budget.
- Sessions are stored only as bounded sanitized cookie records in the login Keychain. Host-only cookies remain exact-host. Outbound cookies are limited to matching trusted HTTPS PornHub hosts.
- Authenticated yt-dlp uses a unique exclusive mode-0600 temporary Netscape cookie file. No browser-cookie import, `--cookies-from-browser`, shell command, or raw `Cookie:` process argument is used.
- Cancellation, helper failure, storage failure, and sign-out remain distinct. A cancelled/closed helper cannot save a late session, and partial sessions are removed after cancellation or failure.

### Lustre Cloud

- Account-scoped Library and Watchlist storage is implemented across the Agent's separate `cloud-collections.sqlite3` cache/outbox, authenticated collection-sync API, and normalized Neon tables. Migration `0012_lustre_cloud_collections.sql` must be applied independently to development and production Neon branches.
- Production collection sync accepts bounded 100-mutation batches with a route-specific 1 MiB request ceiling. Other cloud routes retain the shared 16 KiB ceiling. Mutation writes use a dedicated Postgres transaction client because the Neon HTTP driver cannot execute callback transactions.
- Production Neon has atomically accepted the first 100 Library mutations and their device-location/change records. The fractional-second ISO-8601 response-decoder bug in `CloudCollectionStore` is fixed in Runtime 18 (`Sources/LustreCore/CloudCollectionStore.swift`); the outbox currently holds 353 mutations with cursor zero because the Cloud session challenge returns `server_rejected` before the response reaches the store, not because of the date contract. Keychain approval for the Runtime 18 P-256 device key, then re-checking the agent log, is the next verification step; once the session succeeds, the outbox is expected to drain to zero with the cursor advancing.

- Slice 1 is implemented and deployed: Clerk authenticates browser users; Lustre-owned accounts, devices, pairing challenges, enrollment/session challenges, audits, and revocation live in Neon through Drizzle migrations. Device signatures use one permanent macOS Keychain P-256 key and deterministic, domain-separated envelopes. Local `lustre cloud disconnect` only removes local enrollment metadata.
- The durable transport is a dedicated Cloudflare Worker plus Durable Object gateway. The enrolled agent obtains a fresh signed session, opens the outbound WebSocket, receives `gateway_hello_ack`, and then sends bounded sequenced heartbeats. The Durable Object accepts the socket before parsing application data, restores per-socket attachment metadata after hibernation, rejects malformed or stale messages with stable `4400` close reasons, and sends a local heartbeat acknowledgement before any Vercel request.
- Heartbeats are capped at 131,072 bytes and require strict UTF-8, a valid JSON envelope, a monotonic per-connection sequence, and the complete versioned heartbeat schema. Feed result acknowledgements are separately capped at 118,000 bytes, leaving room for the normal bounded job projection while retaining real per-card AllPornStream frames. Rejected messages are neither acknowledged nor serialized.
- The gateway relays accepted heartbeats asynchronously to authenticated Vercel control-plane routes with a bounded timeout. Relay failure does not disconnect the agent or delay the local acknowledgement. Vercel persists truthful presence, all 29 durable job projections, and command receipts in Neon at wire timestamp precision.
- Outbound command selection is intentionally allowlisted to `feed_sites`, gated `feed_page`, and separately negotiated/gated `destinations_list` plus `queue_url`. Durable receipt replay survives hibernation and transient command-row or relay failures. Feed queue delivery requires negotiated `feed-queue-v1`; download mutation and every other command type remain disabled until they receive equivalent end-to-end acceptance.
- Feed command creation is cached-first and coalesces identical pending/running requests. Exact device/site/query/page results are classified fresh through five minutes and stale through 60 minutes. Cached metadata may render immediately, but queue controls remain disabled until the live refresh succeeds.
- Realtime agents negotiate `command-wake-v1`. After Neon commits a command, Vercel sends a bounded timestamped HMAC notification containing only device and command IDs to the gateway. The device Durable Object wakes its negotiated hibernating sockets with a payload-free `command-available` frame; the agent's single receive pump triggers the normal heartbeat immediately, with the existing 30-second heartbeat retained as fallback.
- Failed commands persist only an optional fixed safe failure code. Provider verification, HTTP, reachability, provider-change, authentication, size, and invalid-request failures map to actionable dashboard text; older agents remain compatible as `unknown`.
- AllPornStream capture runs as one deduplicated asynchronous task per command. Duplicate delivery cannot open another tab, heartbeats continue during the five-minute human-verification window, and local completion triggers an immediate heartbeat. Chrome closes only its dedicated capture tab after the agent accepts the metadata; failure leaves the tab open for retry or inspection.
- The production Cloud dashboard at `https://lustrecli.vercel.app` is Clerk-gated, reads paired-agent state through authenticated Vercel HTTP, and never calls `127.0.0.1:63406` or sees the loopback token, provider cookies, Keychain secrets, raw WebDAV credentials, or transient media URLs.
- Cloud Downloads and Activity show agent-projected original source-page URLs. Presence is truthful (`online`, `offline`, `neverConnected`, or `revoked`) and does not overstate storage, latency, or transfer availability.
- General dashboard polling omits destination commands, but entering either Destinations or an enabled Feed requests a fresh safe `destinations_list` snapshot. Reloading the dashboard therefore cannot leave durable WebDAV profiles hidden until another view happens to load them.
- Cloud Feed metadata browsing is enabled in Production. Requests are coalesced by canonical source/query/page keys, stale results cannot replace newer ones, pagination and normalized search preserve existing cards, and destination/selection/queue controls remain gated until the matching live result succeeds.
- Feed navigation uses numbered previous/next pagination rather than append-only scrolling. The selection action surface is integrated with the floating navigation instead of splitting the card grid, and HQPorner protected thumbnails render through the existing device-bound asset path.
- Feed cards expose a non-queueing Extract action that asks the paired agent for current playback candidates. Temporary direct-media URLs and required safe headers are returned to the authenticated browser for network playback or copying; they are not added to the download queue.
- Downloads is no longer a standalone shell destination. Home's Active, Queued, Failed, and Completed counters open focused modals backed by the complete transfer ledger and inspector. Activity's transfer action returns to Home and opens the matching status modal with the selected job retained.
- The shared floating navigation pill directly exposes Home, Feed, Watchlist, Library, Activity, Settings, and Account. The former hamburger popover is removed. Destinations and Devices are managed from Settings cards and retain their underlying screens and behavior.
- Home, Feed, Watchlist, Library, Activity, Settings, device/destination management, and extraction overlays share the accepted neutral black/gray glass system, large display headings, rounded pill controls, red active accents, and responsive stacking. Feed and Watchlist no longer render the duplicate Lustre Watch header or internal navigation tabs.
- Extraction progress and resolved-source presentation use a provider timeline, a resolution-status card, and compact quality rows while preserving cancellation, keyboard focus, Escape/backdrop closing, partial results, refresh, URL/header copying, source opening, and Infuse actions.
- Feed cards use container-aware typography and controls. Cards at or below 500 px reduce and clamp titles and compact their actions; cards at or below 390 px switch those actions to 30 px icon-only buttons. Large feature cards retain the full presentation.
- Firefox Provider Capture version 1.4.1 is restricted to the exact Cloud origin `https://lustrecli.vercel.app` and packaged at `watch-cloud/extensions/lustre-watch-provider-capture-firefox-1.4.1.zip`; its source remains in `watch-cloud/extensions/lustre-watch-allpornstream-firefox`. The stable Gecko ID `provider-capture@lustre-watch.vercel.app` is only the extension identity. Temporary installation uses Firefox's `about:debugging#/runtime/this-firefox`; a persistent package requires Mozilla signing.
- AllPornStream card previews rotate every two seconds through the bounded thumbnail and distinct `data-images` frames. Hover and keyboard-focus activation are owned by the full card rather than the artwork element because the card's scrim/content siblings overlay the image layer; leaving or blurring the card resets the first frame.
- The account-backed experimental Watchlist persists source-page metadata and watched state in Neon through migration `0008_lustre_watchlist`. The August 9 seed retained 30 same-day queued/completed source items. Extract and Refresh are separate actions; current resolved links remain browser-session state and can be refreshed after provider expiry.
- Watchlist cards remain uniform and compact. Resolved qualities, full temporary URLs, copy actions, headers, source navigation, and refresh controls open in a responsive modal that closes by Escape or backdrop click rather than expanding one grid card.
- Watchlist organization is client-side over the already account-scoped collection and adds no database or transfer traffic. It provides All, Unwatched, Watched, and Providers metrics; title/provider search; provider filtering; newest, oldest, title, and provider sorting; provider or watched-state grouping; and saved-date display. Select Visible follows the filtered result, while selections outside the filter remain intact for later batch actions.
- Watchlist command resolution normalizes raw Drizzle/Neon snake-case rows at the repository boundary before returning the camel-case application contract. This prevents a successfully persisted resolve command from surfacing as the generic `Unable to process the device request` error.
- Watchlist single and batch downloads use the same account-owned Watchlist-to-`queue_url` command path. The gateway accepts the optional stored title only when it is non-empty and at most 512 characters, then forwards it to the agent without weakening the existing URL, destination, quality, capability, payload-size, or replay boundaries.
- The Home queued-download modal supports full-row pointer dragging and `Alt`+Arrow keyboard ordering while retaining click selection. The browser applies the order optimistically and rolls back on command failure. The bounded `jobs_reorder` command accepts 1–50 unique UUIDs, the Agent persists the resulting priorities, and heartbeat projections carry `queuePriority` back to Cloud.
- Migration `0010_lustre_queue_priority.sql` adds the priority field to the Neon job projection. The migration and Cloud queue-ordering code are present in the current local working tree but are not yet applied or deployed.
- The temporary `/feed-acceptance` canary requires an exact Clerk subject plus an explicit kill switch. It is disabled in the final production deployment and returns `404`, including for the previously allowlisted account.
- Protected Feed media uses short-lived, device-bound Vercel tickets and the separate `lustre-feed-assets` Cloudflare Worker. Tickets bind the exact URL and media kind; the Worker enforces HTTPS provider-host allowlists, exact production CORS, safe redirects, expected content types, 6 MiB image and 16 MiB video limits, a 20-second upstream timeout, no credential forwarding, and `no-store` responses. The browser makes no direct protected-provider request.
- K2 production acceptance rendered 50 protected HQPorner thumbnails, advanced a four-scene hover preview, and rendered 42 protected PornHub thumbnails. Blocking the asset Worker preserved metadata, agent connectivity, 29 unchanged jobs, and zero active transfers.
- K4 adds individual-card Feed queueing with one browser-generated request UUID retained across retry, exact account/device Feed-result provenance, recent destination provenance, canonical payload enforcement, and caller-supplied job IDs. Crash-window replay validates the immutable job/source/destination tuple and returns the existing job rather than creating a second transfer.
- K4 production acceptance forced acknowledgement persistence failure after one HQPorner queue command to Seedbox3. Neon temporarily showed the command running without an acknowledgement while SQLite contained exactly one matching job. Restoring persistence completed the same command and projected the same job ID; there was exactly one `queue_url` command, one durable job, and no duplicate transfer. The transfer completed before cancellation, its exact 1,112,455,608-byte remote file was verified and deleted, and Seedbox3 subsequently returned `404` for that path.
- Current production artifacts are Vercel deployment `dpl_Bg8d5geh8NLtJHyAy5WYsb4wqVZN` at `https://lustrecli.vercel.app`, gateway version `f760299c-cc50-441e-9d5f-56df7ea503bd` at `lustre-gateway.knath2000.workers.dev`, and asset Worker version `0ff6183d-e5b9-483b-aad0-8c65e01c7075` at `lustre-feed-assets.knath2000.workers.dev`. Feed, destinations, queueing, media, command wake, extraction, and Watchlist are enabled in Production.

- The Next.js UI is backed by the live loopback agent rather than fabricated telemetry.
- Downloads, Activity, Destinations, Settings, Queue Transfer, Feed, Force Start, and PornHub auth controls call the real API.
- Auth poll/action responses are sequenced so stale polling cannot overwrite a newer sign-in, cancellation, or sign-out result.
- Browser-held bearer tokens remain in the current React session only.
- AllPornStream, HQPorner, and PornHub expose agent-owned provider-native search. Search text is normalized and bounded, provider URLs are constructed from fixed trusted origins, pagination preserves the active query, and the Next.js proxy preserves the complete query string. AllPornStream uses its current `s` parameter, HQPorner uses `q`, and PornHub uses `/video/search?search=...`.
- The Feed toolbar keeps source, search, destination, and refresh controls in a deliberate primary grid with a separate result/query metadata row. Search is a horizontal compound control; clearing an active query reloads the ordinary feed; desktop, medium, and mobile layouts use explicit grid areas.

### PornHub output naming

- Agent-owned yt-dlp still writes to a private fixed working template, then Lustre moves the single validated output through the shared `FilenamePolicy`.
- Final PornHub filenames use the sanitized metadata title plus the validated PornHub viewkey-derived stable suffix and the actual materialized extension. This replaces the collision-prone generic `Lustre-PornHub.mp4` name while preserving deterministic output discovery and path safety.
- Staged WebDAV upload preserves that materialized filename. Existing remote-file collision behavior remains ordinary WebDAV `PUT` semantics; Lustre does not perform a remote existence check or conditional rename.

## Transfer-progress implementation

`DownloadJob` persists optional active-phase telemetry while retaining the compatibility aliases `progress`, `downloadedBytes`, and `totalBytes`. The durable fields are `transferPhase`, `phaseProgress`, `phaseBytes`, `phaseTotalBytes`, `phaseTotalIsEstimated`, `phaseBytesPerSecond`, and `phaseETASeconds`.

- `YtDlpProgressEventChannel` is the sole bounded async typed-event primitive. It has open, finished, and cancelled terminal states; one identity-protected suspended consumer; direct handoff; buffer-backed FIFO/coalescing; graceful drain; abortive cancellation; and static errors only. The former duplicate mailbox source and tests are removed.
- `StreamingProcessRunner` uses fixed 16 KiB independent Darwin read loops rather than raw `AsyncStream<Data>` buffering. **Both** streams are incrementally decoded: stdout carries yt-dlp's `--progress-template` records into the bounded channel, while stderr is parsed for progress records and retained as bounded diagnostics. One separate consumer invokes callbacks serially. Success waits for child exit, both EOFs, final decoder processing, channel drain, and callback completion; child exit is awaited without blocking a cooperative-pool thread (`isRunning` polling, not `Process.waitUntilExit()`). Timeout, caller cancellation, decoder/channel failure, and launch failure use static errors and lifecycle cleanup/reaping.
- `PornHubYtDlp` now delegates process execution to that runner. Its materialization command adds `--newline`, `--progress`, and one strict `--progress-template` for `LUSTRE_PROGRESS:v1`'s ten tab-separated fields. **yt-dlp emits that template on stdout**, so progress is parsed from stdout rather than stderr (`yt-dlp --progress-to-stderr` is not used). The component is the fixed safe `media` class. Parsed samples flow through the existing `DownloadProgress` callback; valid protocol records are excluded from diagnostics. Generic yt-dlp materialization does not pass the template yet, so it still reports phase-only telemetry.
- Cookie-file handling remains private: each authenticated invocation receives an exclusive mode-0600 Netscape file, and its path/value never enter API output, durable jobs, logs, or diagnostics. Fake local executables cover command construction and lifecycle behavior. A real staged PornHub transfer subsequently confirmed materialization telemetry, title/viewkey output naming, and live WebDAV upload telemetry without exposing session data.
- `DownloadJobRunner` starts local and staged yt-dlp work as `.materializing`, persists phase-aware samples without suppressing phase/total/counter-reset transitions, rejects stale materializing/post-processing callbacks after `.uploading`, and clears stale speed/ETA on phase completion or upload entry. Repeated comparable samples retain the bounded 512 KiB/0.5 second durability cadence.
- WebDAV file and direct-stream PUT paths emit `.uploading` telemetry from `URLSessionTaskDelegate.didSendBodyData`. A lock-protected coalescing reporter retains at most one latest sample and has at most one delivery task; it flushes a final exact sample only after an accepted 2xx response and stops/joins on cancellation or failure. Direct streamed PUTs use URLSession telemetry rather than competing source-read counters. TLS, redirect, authentication, and response-validation policy are unchanged.
- The Lustre Cloud frontend has one shared job contract and one phase-aware display model. Dashboard cards, the Downloads ledger, and the inspector show phase labels, determinate or indeterminate progress, exact/estimated/unknown totals, bytes, supplied speed, and supplied ETA without aggregate phase weighting or invented values. Static/terminal jobs do not animate; reduced-motion users receive a stable indeterminate segment.

Resolved follow-up (2026-11-26): the intermittently hanging `StreamingProcessRunner.waitForExit()` fixture was a deterministic deadlock, not a flake. `Process.waitUntilExit()` blocks the calling thread on a private run loop and can miss the termination notification when `terminate()` races it from another thread; the wait then never returns even though the child is already gone, wedging the runner and its job forever while the abort path waited for the same cooperative thread. The runner now polls `process.isRunning` (yielding between checks) and the terminate grace period is async. The reproduction (`testCancellationDuringHeavyStdoutProgressDoesNotCrash`) previously ran indefinitely and now completes in ~2.6 s; all 11 runner tests pass and the aggregate suite is 250/251, with the single failure being the pre-existing environment-dependent `browserExtensionRequired` Feed case.

## Native LustreStudio queue-priority contract — 2026-08-17

- `DownloadJob.queuePriority` is optional for backward-compatible decoding of existing SQLite rows.
- New jobs receive the next available numeric priority.
- `POST /v1/jobs/order` accepts an ordered list of job IDs, ignores IDs that are not currently queued, preserves omitted queued jobs after the supplied IDs, and rewrites contiguous priorities.
- Ordinary scheduling sorts queued jobs by `queuePriority`, then `createdAt`, then UUID. This is the authoritative order used when one of the three entitlement-controlled download slots becomes available.
- Retry and resume preserve the durable job and its priority. Force Start remains the only action that intentionally bypasses ordinary priority and concurrency admission.
- Native LustreStudio commit `e3b583f` consumes this contract; Agent commit `cfed14f` implements it.
- The Agent Debug and release builds passed. Tests could not start in the selected local Swift toolchain because `XCTest` was unavailable.

## Transfer throughput — 2026-12-02

- Direct media downloads support a dynamic range-chunk scheduler behind `downloadParallelRangeEnabled`. Each worker owns one HTTP/1.1 connection, pulls the next 8 MB chunk, and writes at the chunk's offset. A worker whose chunk falls below `max(0.35 MB/s, 35% of the best observed chunk rate)` recycles its session for the next chunk. Files are sparsely preallocated with `truncate(atOffset:)`; progress is retry-safe per chunk.
- The scheduler falls back to single-stream when HEAD fails, ranges are not advertised, total size is unknown, or a mid-download range request returns `200`. That avoids corrupting the partial file on If-Range mismatch.
- Local Runtime 17 is configured with `downloadParallelRangeEnabled=true` and `downloadMaxStreamsPerJob=4`. Live MixDrop testing moved 77 MB in 8 s and 243 MB in 20 s (~10–14 MB/s), versus the previous ~0.49–0.51 MB/s plateau.
- `URLSessionHLSMaterializer` now uses a bounded segment queue: StreamCash three workers, LuluStream one worker because `.tnmr.org` returns 429 for concurrent segments, other URLSession HLS two workers. Segments are decrypted inline before writing rather than in a second full pass. A live StreamCash job logged `workers=3`, reported ~4.3 MB/s, and materialized 79.5 MB; the old path measured ~1.2–1.6 MB/s.
- `FFmpegHLSMaterializer` passes `-http_multiple 1 -http_persistent 1` for the ffmpeg HLS path used by Vidara/PMVHaven. Live Vidara/PMVHaven validation is still pending.
- Eporner is deployed on Runtime 17: the app hands over its yt-dlp-resolved `.mp4`/`.m3u8` URL, the Agent treats it as `ProviderKind.eporner`, direct media uses the range scheduler, HLS uses the three-worker URLSession path, and one assisted-media failure triggers a fresh generic yt-dlp resolution before the job is failed. Generic yt-dlp materialization also uses `--concurrent-fragments 4` for fragmented formats.
- yt-dlp/PornHub is unchanged.
- Remaining work: adaptive LuluStream segment concurrency (1 → 2 with 429 backoff), an explicit per-host aggregate connection budget, a real parallel-range `lustre bench` mode, and committing/pinning the Agent source for a packaged app build.
- Full record: `docs/SESSION_2026_12_02_TRANSFER_THROUGHPUT.md`.

## Verification commands

Latest recorded verification:

- The August 18 Cloud queue-ordering work passed 115 web tests (93 base plus 22 Lustre Watch tests), the Next.js 16.2.11 production build, focused queue/device-contract tests, the Swift release build, and `git diff --check`. Focused lint still reports the two pre-existing `set-state-in-effect` errors in `cloud-full-dashboard.tsx` and `downloads-view.tsx`.
- The August 15 unified-shell, Firefox capture, Feed preview, compact-card, and Watchlist-organization work passed 111 web tests (89 base plus 22 Lustre Watch tests), the Next.js production build, four Firefox extension classifier tests, and `git diff --check`. The final full-card preview activation fix is commit `23402c2`.
- The August 15 gateway title-contract fix passed 8 gateway tests, generated types, TypeScript, and a Wrangler dry run before gateway version `e2ee48a9-ea11-4fb1-9313-749c8e7a2816` deployed. Four previously stuck Watchlist commands completed after automatic reconnect and projected their durable jobs.
- The August 15 Vidara fix passed a Swift release build, `git diff --check`, and an exact live one-second ffmpeg probe. The live source then completed successfully when retried by the user. Focused Swift tests could not start because the selected Command Line Tools SDK did not provide `XCTest`.
- The last Cloud command-delivery acceptance passed 183 Swift tests. K1 later encountered an intermittent process-fixture aggregate flake; all 8 affected tests passed on immediate rerun. K2 did not change or restart the agent.
- Frontend: 72 tests passed; TypeScript and the Next.js production build passed.
- The August 9 Watchlist modal release passed all 85 frontend tests and the Next.js production build. The production alias returned HTTP `200`; the managed agent remained running as PID 2134 and SQLite reported zero queued, running, or paused jobs.
- K4 focused Swift acceptance passed 6 caller-ID and Cloud remote-control tests; an isolated Swift release build passed. The pre-existing aggregate SwiftPM build lock was left untouched.
- Gateway: 5 tests and static/type checks passed before deployment of version `06da3333-b17e-4d78-98a2-6cce2801c251`.
- Near-instant Feed validation passed 10 focused Swift tests, 73 web tests and the Next.js production build, plus 5 gateway tests and static/type checks. Production migration `0006_lustre_feed_command_cache` applied successfully; the restarted agent negotiated `command-wake-v1` after zero active transfers were confirmed.
- Asset Worker: 5 tests, typecheck, Wrangler dry run, production deployment, and unauthenticated `401` probe passed.
- Gateway tests, static checks, and Wrangler dry run passed before the K1/K1.1 canaries; the gateway was unchanged in K2.
- K2 browser acceptance verified 50 HQPorner and 42 PornHub protected thumbnails, a four-scene hover preview, zero direct protected-provider requests, and graceful metadata-only degradation when the asset Worker was blocked.
- The unrelated pre-existing lint errors in `cloud-dashboard-view.tsx` and `cloud-home-view.tsx` remain unchanged; do not record the repository-wide lint command as green until those are repaired.
- `git diff --check`: passed.

Run before release:

```sh
swift test
swift build -c release
git diff --check

cd web
npm test
npm run lint
npm run build
```

Real-account/manual checks that cannot be replaced by fixtures:

1. Visible PornHub sign-in closes only after semantic validation.
2. Regular PornHub feed changes between authenticated homepage and anonymous homepage after sign-in/sign-out.
3. Subscriptions, Liked, and Favorites remain authenticated-only.
4. Repeat real-account PornHub transfer checks after material provider/yt-dlp changes; the current revision has been observed resolving and materializing without exposing cookies.
5. Repeat staged PornHub → WebDAV telemetry checks after transport changes; the current revision has been observed reporting both live materialization and upload phases.
6. Repeat the Chrome-assisted AllPornStream Feed check after extension/native-message changes; the current revision completed `lustre feed verify --site allpornstream` against the live site and returned 50 bounded cards without queueing a transfer.

## Current StreamTape player repair

- Commit `0e16730c29940c1ec547c1edfea72ba1ddac7d4d` repairs current StreamTape resolution in the persistent Agent.
- JavaScript-derived trusted link assignments outrank invalid hidden values. Evaluation is bounded to quoted strings, concatenation, and chained integer-only `.substring(...)`.
- `/get_video` candidates receive `stream=1` and are probed with HEAD plus embed Referer/User-Agent, then a one-byte ranged GET fallback.
- Redirects must remain public HTTPS and terminate on an approved `tapecontent.net` MP4 host. Malformed expressions, rejected hosts, invalid tokens, and redirect failures remain distinct diagnostics.
- Queued jobs retain the AllPornStream post URL, not expiring StreamTape or CDN URLs.
- Focused StreamTape and AllPornStream tests passed 33/33. Live embed `xmBe2WwJ2AtkM08` resolved to `tapecontent.net`; a one-byte media probe returned HTTP 206 and `video/mp4`.
- The full run executed 229 tests with relevant coverage passing; one unrelated browser-extension-required Feed test failed.
- LustreStudio commit `604abf1` pins this Agent in verified installer `LustreStudio-2.2.7-build10-unsigned.dmg`, SHA-256 `5c43314f4fdb0ea07e66f903d302f053c0c738b10216a9d8cddc8ea406855870`.
- Later Runtime 11 activation is a separate deployment-state milestone; verify the running Agent independently of source and installer contents.

## Chunked downloads: adaptive HLS, per-host governor, range observations (2026-12-02)

- The parallel range scheduler is provider-agnostic: any `mediaKind == .direct` quality uses it when `downloadParallelRangeEnabled` is on, including app-assisted resolutions such as Eporner. The downloader probes `HEAD`/`Accept-Ranges`, requires a real `206`, and falls back to single-stream otherwise.
- `AgentConfiguration` gained `downloadMaxConnectionsPerHost` (`0` = unlimited, clamped `0...64`) and `hlsAdaptiveConcurrencyEnabled` (default `true`). Decoding is field-by-field via `decodeIfPresent`, so an existing `agent_config.json` predating the new keys keeps its `downloadParallelRangeEnabled` value instead of resetting to defaults.
- `AdaptiveConcurrencyController` bounds URLSession HLS segment workers and permanently drops to one worker on the first `429`/`403`; surplus workers retire and one keeps draining. `403` is retryable only for segment fetches.
- `HostConnectionGovernor` enforces the per-host connection cap across concurrent jobs. The range downloader holds a slot per chunk; HLS holds a slot only around the segment network fetch.
- `ProviderCDNRegistry` records `rangeSupport`/`observedBytesPerSecond` per host through `observeRangeSupport`; `ParallelRangeDownloader` reports each probe via `onRangeProbe`, which `DownloadJobRunner` forwards to the registry. A later discovery observation never clears a recorded range result.
- `swift build` passes. New `AdaptiveConcurrencyControllerTests` (4) and `HostConnectionGovernorTests` (4) pass; `AgentConfigurationTests` gained a legacy-config regression guard and clamp coverage; `ProviderCDNRegistryTests` gained range-support recording/persistence coverage.
- Extending chunking to another resolver is an assisted-resolution change, not a download-engine change: resolve the media URL, hand the Agent `{ mediaURL, headers, mediaKind }`, and keep yt-dlp as the fallback for fragmented/DASH. Enable per provider behind the allow-list.

## Download-speed follow-ups: Lulu probe-up, forced ranges, progressive handoff (2026-12-03)

- LuluStream HLS starts at one URLSession worker and probes a second after three successful segments. `AdaptiveConcurrencyController` raises the limit once and never above `hls.luluMaxWorkers`; any 429/403 permanently drops to one worker and cancels the probe.
- `ParallelRangeDownloader` probes `bytes=0-1023` even when `Accept-Ranges` is absent, logs `range probe: host=… header=… result=…` plus the raw status/`Content-Range`, and still abandons a `200` response without buffering the body. Chunks grow to 16 MB above 2 GiB and 32 MB above 8 GiB.
- New config keys: `hls.luluProbeUpEnabled`, `hls.luluMaxWorkers`, `hls.segmentWorkers`, `hls.vidaraURLSessionEnabled`, `hls.pmvhavenURLSessionEnabled`, `download.ytDlpFragments`. `download.maxConnectionsPerHost` now defaults to 16. All are available through `lustre config`.
- Generic yt-dlp uses configured fragment concurrency and `--continue`. `lustre bench --ranges N` exercises the real range scheduler.
- Vidara and PMVHaven can opt into the URLSession HLS path, but both flags default off pending live A/B; ffmpeg remains the fallback.
- The app-side progressive handoff is implemented in `pmvhavendownloader`: a deferred yt-dlp quality that resolves to one progressive HTTPS file is handed to the Agent as an assisted `.direct` resolution. `+` selectors, manifests, and non-PornHub sources for the PornHub provider are rejected.
- Targeted verification passed 70 tests plus debug/release builds. The full suite still hangs in the pre-existing PornHub helper-process test; it is unrelated to these changes.

## Download reliability refactor (2026-12-26, not yet released)

Merged to `main` from `refactor/download-runs`. LustreStudio's `LUSTRECLI_REVISION` still pins `c63e7ab`, so its DMG script needs this checkout at that commit until the pin is updated. HTTP and Cloud payloads are unchanged, apart from `413` for oversized loopback requests. Installed locally as Runtime 24 on 2026-12-26.

- Job changes are atomic and belong to a run, so progress can no longer undo a pause or cancel, and startup recovery cannot requeue a running job.
- Pause and resume continue parallel-range downloads from their completed ranges. Final sizes and returned ranges are checked. Weak ETags are no longer sent in `If-Range`.
- Cancelling an HLS job no longer starts the fallback engine, and permanent HTTP errors such as 404 are not retried.
- WebDAV streaming no longer blocks Swift's shared threads, and it stops when cancelled.
- The loopback server rejects invalid and oversized requests instead of crashing, and survives a listener failure after startup.
- `rclone` output is read while it runs, so large folder listings no longer stall.
- `LUSTRE_TEST_SKIP_SAFETY` no longer exists. URL safety checks cannot be turned off through the environment.
- Not verified: live providers, a real WebDAV server and Google Drive.
