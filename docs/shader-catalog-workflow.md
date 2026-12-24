# Local shader library workflow

The Mac app owns publication. Apple TV discovers the Mac on the local network, pairs once with Mac approval, and downloads catalog sources and previews over TLS. Compatible shader changes require no app release.

For setup and everyday controls, follow the [user quickstart](quickstart.md). For component ownership, protocol messages, credentials, storage, and developer setup, see the [technical reference](local-shader-serving.md). This guide keeps the authoring and publication overview.

## Configure and pair

1. Open **HolodeckMac → Settings → Shader Library → Choose Folder** and select an authoring folder.
2. Wait for **Serving shaders on the local network**. Keep the Mac app running; its viewer window may be closed.
3. Open Holodeck on Apple TV on the same network and allow local-network access. One available Mac connects automatically; several show a chooser.
4. Compare the six-digit code on both devices, then click **Approve** in the Mac's Shader Library settings.
5. Use **Reload Shaders** on Mac after edits. Use **Refresh from Mac** on TV for an immediate check.

A remembered Mac is never silently replaced by another server. Choose **Connected to [Mac name]** to switch hosts or **Change Mac** to repair pairing after a changed host key. **Revoke** cancels that TV's active connection and prevents further downloads. Its previously cached scenes remain playable.

## Authoring format

```text
index.json                          # ordered shader IDs, defaultShaderID, optional collections
shared/common.metal
shared/material.metal               # required by shaders that declare material helpers
shared/fragment.metal
shaders/<id>/metadata.json           # id, name, category, description, colors, shared, discovery
shaders/<id>/body.metal
```

Only indexed shaders are loaded, in index order. A selected root alias is resolved once before opening the directory; symbolic links and special files inside that root are rejected. Reads pin directory/file descriptors and stop at each byte limit even if a file grows during reading. Retargeting an alias cannot redirect an already-open reader. Each source component must be UTF-8. Shared declarations must be `["common", "fragment"]` or `["common", "material", "fragment"]`. Sources concatenate common helpers, optional material helpers, body, and fragment wrapper without rewriting source bytes or attribution comments. Collections and supported metadata use the existing catalog schema. Discovery labels retain existing normalization and optional-field recovery.

The loader generates previews and ignores legacy `preview.png`/`preview.json` files in the authoring folder. Git, Python, repository scripts, commits, and Xcode tools are unnecessary for publication from the app. Update dates use the latest modification time of a shader's metadata, body, and declared helpers.

Preview generation uses the shared offscreen renderer at 1280×720 and three seconds with the sRGB target. Successful PNGs are cached in app-owned storage by assembled-source hash, settings, and renderer version. Cache hashes and decoded images are checked before reuse; corrupt entries are regenerated, and unused cache entries are pruned after successful reload. Source or helper changes regenerate affected previews; metadata-only changes reuse successful renders.

A failed shader compile, GPU render, or PNG encoding uses an opaque gradient from the two metadata colors and displays a per-shader warning in Settings. Fallbacks are retried on each reload; successful regeneration clears their warning. Missing source files, invalid metadata, or storage failures reject reload and preserve the previous publication. Size-limit failures name the offending file or shader, observed byte count and limit; preliminary authoring-manifest checks are distinguished from final publication-manifest checks; empty and invalid-UTF-8 sources have separate diagnostics. Limits are enforced here even when Python authoring validation and SDK compilation succeed. Reloads are serialized while the current immutable assets remain available to connected TVs during generation. `DirectoryCatalog.reload(from:)` returns a `CatalogReloadResult` containing the validated catalog and preview warnings. Local publications use the schema-2 manifest format described below.

The selected directory is persisted with a plain bookmark. The personal Mac app is unsandboxed. With requests disabled, the directory is read at startup and on explicit reload. Request management serializes its own preparation with the checkout lease; a missing or rejected cache can be rebuilt from the current clean checkout without a network fetch or model invocation. There is no directory watcher. Copying a complete candidate into app-owned storage keeps served bytes independent of subsequent edits. Validation failure names its file and leaves the previous publication available. The copied publication can also be restored when authoring access fails after restart.

## Revisions, transport, and trust

A local revision is the SHA-256 digest of the exact sorted-key schema-2 manifest bytes, including metadata and asset hashes. The wire manifest omits `sourceRevision`; the validated in-memory model receives that 64-character digest as its revision. Older local wire/cache formats are rejected without migration. Per-shader and collection array order is significant.

The Mac advertises `_holodeck._tcp` in `local.` with protocol version, stable Mac UUID, and display name. TV uses `NWBrowser`, then resolves SRV and numeric addresses using `DNSServiceResolve` and `DNSServiceGetAddrInfo`, both with `kDNSServiceFlagsForceMulticast`. The SRV hostname must end in `.local`; sockets accept only private or link-local destinations on the discovered interface. Loopback is enabled only for integration tests. Public IPs, DNS names, multicast destinations, and globally routable IPv6 are rejected before connecting.

The Mac's TLS 1.3 identity is generated with Apple's Swift Certificates library and persisted in Keychain; that library is restricted to macOS. Certificate verification disables network fetching and pins the public key after approved pairing. The six-digit code derives from TLS exported key material for that connection. Approval issues a random 256-bit per-TV credential. TV persists its credential and host pin in Keychain; Mac persists only the credential hash and approval. A changed host key fails closed until the user explicitly repairs the pairing.

A frame contains a four-byte big-endian JSON-header length, the JSON control message, then an optional binary payload. Control messages include a protocol version and payload length. Operations are `hello`, `pair`, `pairStatus`, `authenticate`, and `asset`; catalog requests are a current revision lookup or an asset path at a fixed revision. No catalog assets are released before approval/authentication. Every asset belongs to a validated snapshot allowlist. A connection pins its current revision, and publications used by active transfers survive reloads.

| Bound | Maximum |
| --- | --- |
| JSON frame header / revision response | 64 KiB |
| Catalog manifest | 2 MiB |
| One assembled source | 1 MiB |
| All sources | 16 MiB |
| One preview / binary frame payload | 8 MiB |
| Active server connections | 16 |
| Transfer / connection timeout | 30 seconds |
| Pending approval | 5 minutes |

All TV asset paths, including previews, use an injected `CatalogSource`. `DirectoryCatalog` supplies the Mac viewer; `LocalCatalogClient` supplies TV. Production code has no URLSession downloader, GitHub URL, public DNS resolver, or public-network fallback.

## Playback and offline behavior

TV applies a verified disk cache before requesting updates. A full candidate manifest and every source are verified before an atomic `snapshot.json` write. A failed update preserves the prior cache. Preview hashes, disk caching, bounded memory caches, independent fetching, decoding, retry policy, and gradient fallback remain unchanged.

Ordinary launch and foreground checks retain a 15-minute monotonic throttle once a usable cache exists. Explicit checks and reconnection bypass it. Concurrent refreshes share one operation. Mac authoring changes do not become visible until startup or **Reload Shaders**.

TV playback retains its existing pipeline during catalog updates. Revised source compiles when selected or on subsequent launch. A removed active shader continues playing; a missing saved ID resolves to the new default next launch. Mac replaces changed active source after successful compilation. Selection failures retain working playback.

No usable TV cache means the user must configure and open the Mac app and approve the TV. Searching, local-network permission denial, awaiting approval, disconnection, incompatible version, and changed-key states have distinct messages. Revocation does not erase cached scenes.

## Validation

Run `swift test --package-path HolodeckCore`. Set `HOLODECK_AUTHORING_FIXTURE=/absolute/path/to/HolodeckShaders` to additionally load, compile, render, animate, and verify generated previews from a local authoring repository without supplied PNGs. Run both app schemes' tests with injected fixtures. The Mac UI includes a real folder-picker, manual-reload, invalid-file rollback, and bookmark-relaunch test.

Set `HOLODECK_LAN_TEST=1` for the shared-core test that advertises a real Bonjour service, resolves it using multicast-only DNS-SD on a private interface, compares the TLS pairing codes, approves the client, downloads a revision, and reconnects using its saved Keychain credential. Test identities and approvals use isolated namespaces and are removed afterward.

The opt-in TV UI test `testPhysicalLocalNetworkPairingAndRememberedPlayback` uses the real network client and disk cache. Enable it with `TEST_RUNNER_HOLODECK_PHYSICAL_LAN_TEST=1` when running `xcodebuild HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests test` against a physical Apple TV. Run an isolated debug Mac app with `--ui-test-storage-suite Holodeck.physical-mac-validation --ui-test-local-library --ui-test-local-network`, choose the authoring folder, and leave Shader Library settings open. Compare the code printed by the TV test with the Mac request and click **Approve**. The test checks rendered playback and a credential-based reconnect after relaunch, then removes its TV test credentials and cache. Remove the Mac test namespace afterward using its existing test cleanup launch argument.

Also set `TEST_RUNNER_HOLODECK_PHYSICAL_OFFLINE_TEST=1` to pause that test after reconnecting. When it prints the offline-check prompt, quit the Mac validation app. It verifies disconnection and cached playback after another TV relaunch.

Before release, verify physical Mac-to-Apple-TV discovery and matching pairing codes, local-network permission denial/recovery, revocation, host-key repair, sleep/wake, offline playback, and updates while playing. Block WAN access while retaining LAN/mDNS access to confirm the complete physical flow works without internet. Automated loopback TLS tests do not establish router or device privacy behavior.

Implementation: [directory loader](../HolodeckCore/Sources/HolodeckCatalog/DirectoryCatalog.swift), [LAN server](../HolodeckCore/Sources/HolodeckHost/LocalCatalogServer.swift), [TV client](../HolodeckCore/Sources/HolodeckLAN/LocalCatalogClient.swift), [resolver](../HolodeckCore/Sources/HolodeckLAN/LocalDiscovery.swift), [framing and trust](../HolodeckCore/Sources/HolodeckLAN/LocalTransport.swift), and [cache service](../HolodeckCore/Sources/HolodeckCatalog/CatalogService.swift).

## Managed request failures

Generated requests require real previews for their output and every shader whose assembled source changed. Unrelated preview failures may use gradients and remain visible as Settings warnings. TV delivery requests repair only after a successful fresh catalog check identifies a missing output or compilation of that output fails; connection, snapshot, cancellation and supersession failures retry delivery instead.

Suspension is recorded against the execution before its process group is stopped. A quick wake cannot turn that interruption into an operational failure. Known orphan workers are reconciled before another request or cleanup acquires the checkout. Cleanup retries retain terminal job outcomes, so a failed creative request does not lock browsing again. Failed cleanup can be retried with corrected owned folder/tool paths in Settings; explicit detachment disables management and retains checkout files, patches and logs. Ignored files are outside host enforcement. The host does not inventory, back up, fingerprint, restore or delete them, including ignored caches, nested repositories and special files. Existing ignored-file backups are retained as request evidence until record deletion. Actual publication inputs must belong to the verified candidate and committed tree; ignored inputs cannot be published or force-added. Unrelated Git checkout transformations are permitted, but publication inputs must match committed bytes exactly and submodules are unsupported.

Startup initializes the journal and configuration before restoring or rebuilding the publication. Required owner recovery and cleanup run first, followed by publication maintenance, then ordinary queued work. Startup may reuse a valid schema-2 cache; **Rebuild Library** forces a fresh publication even when that cache is valid. Sleep pauses the rebuild; checkout-lock contention reports an immediate retry error, while a failed rebuild preserves the served publication.

Reconciliation failures appear under **Checkout Recovery**, even without a pending cleanup record, with retry and checkout-wide detachment controls. Detachment first persists its intent and disables requests. It becomes final only after owned processes stop; a failed termination remains visible across restart, and **Retry Recovery** finishes that detachment. Checkout contents, patches and logs remain available. A separate checkout acknowledgement survives deleting creative records and restarting the app. To reuse it, select the clean checkout and verify setup again. Setup acquires its lease, accepts only the acknowledged owner and checkout identity, and removes the retained marker after all checks pass. Unknown ownership and legacy records without proof remain rejected.

Publication warnings carry the installed revision and an operation sequence. Settings applies them only to that revision; unrelated journal updates preserve manual reload warnings and folder, bookmark or server errors.

Publication calls fail promptly with a typed local failure when reconciliation or cleanup records a blocking error. Coalesced callers each finish once; the service separately remembers their publication intent, including forced rebuilding. Successful recovery schedules one automatic attempt ahead of ordinary jobs. Suspension and active recovery keep waiting; a second recovery failure waits for another recovery action, while an operational publication failure ends the automatic attempt and remains visible for explicit retry. Disabling requests, detaching or replacing the checkout clears this session-local intent; validated cleanup path/tool repairs retain it. Restart follows normal startup restoration/bootstrap.

Mac settings observes sequenced local publication operation state separately from revision-qualified preview warnings. The reload indicator ends on failure and reflects automatic preparation; the original error remains during automatic retry. A successful operation clears its publication error, while stale completions and unrelated folder/bookmark, manual reload and server diagnostics remain protected. These local states do not change the TV protocol or journal format.

Detached reuse requires equality of the original canonical repository path and the optional acknowledged checkout ID, in addition to the request and journal-directory proof. Selecting an alias of that location is supported. Copies retaining `.git` identity files and actual folder moves are rejected; moved detached folders must return to their acknowledged location. Successful setup consumes only the matching path/identity acknowledgement. Owned cleanup follows the same original-path rule.

## Request reliability and recovery

Failed reconciliation refuses new submissions while retaining accepted requests. Retry Recovery is an operator action. Cleanup and detachment bind the canonical repository path and matching known checkout IDs; copying `.git` does not make two folders the same checkout. An owned checkout must be restored to its original path before reuse, or explicitly detached and replaced with a fresh clean checkout. Historical detached records without matching live ownership do not disable a subsequently verified checkout.

Process recovery is separate from discarding work. Its durable sidecar records the exact journal, known checkout and continuation: resume unfinished work, retain a published result, finish cleanup already required by the request, or finish detachment. Successful **Retry Recovery** resumes eligible jobs when requests are enabled and the Mac is awake. A damaged optional configuration snapshot does not prevent stopping known processes. If no authoritative checkout can be established, Settings opens the specific recovery journal for repair and does not guess the selected folder. Pending recovery blocks record deletion, verification and checkout reuse.

Captured commands and streaming Codex runs share a retained Python session supervisor. Startup registers the supervisor and gated command before execution; the supervisor remains alive until verified descendants settle. `children.json` retains its array format, and bounded `supervision.json` records the supervisor and command birth identities, lifecycle, actual command exit status and unresolved failures. Native teardown first requests supervisor shutdown, then provides verified fallback cleanup. A missing ownership anchor retains conservative recovery for unfamiliar processes. Registry capacity or observation errors never bypass termination of verified work; unresolved process or external-pipe ownership requires recovery or explicit Detach before reuse.

Choosing a folder serializes loading, publication and accepted request configuration. The visible folder and bookmark change only after success; rejection retains the previous folder and served publication. **Rebuild Library** is available for a selected folder with requests disabled, and Rebuild and Verify await selection before choosing their checkout. A failed preference rollback requires recovery before another selection. Startup bookmark proposals use the same selection task as reloads; Verify awaits acceptance or rejection before choosing its checkout. A rejected proposal reports its error while cached serving continues with the accepted configuration.

Rebuild Library has a Cancel Library Preparation action for both manual and automatic preparation. Cancellation stops registered checker/compiler/GPU descendants, settles callers, and leaves queued requests intact. Teardown allows five seconds for graceful exit and five seconds after escalation; failure retains process evidence and requires recovery before checkout reuse. Lock contention fails immediately with a retry diagnostic. Non-regular publication inputs are rejected without opening a blocking stream. Owned file-type obstructions are quarantined under `.git/holodeck-recovery` before tracked files are restored. Their UUID-to-original-path metadata is persisted before moving files; metadata failure leaves the original untouched, and rename failure retains the mapping. Unrelated ignored files remain outside cleanup.

Coalesced catalog refreshes retain every explicit operation correlation ID for that task; anonymous refreshes do not erase them. Duplicate catalog alerts are suppressed only when an explicit ID matches an existing origin-specific error. Each native checker identity probe has a 30-second budget, and startup, timeout, malformed-response and identity-mismatch diagnostics remain distinct. Only an actual mismatch recommends updating the app/library pair.

Publication errors remain visible through another preparation attempt and clear on successful publication, successful setup verification, or explicit detachment of the associated checkout. Approval and revocation errors cannot hide independent catalog alerts. Transient TV renderer failures retry delivery; only known shader compilation, entry-point or pipeline-interface defects request Codex repair. Pipeline diagnostics retain the original Metal error; unknown driver errors remain transient. Cadence selection tolerates 0.1% nominal refresh-rate variation, including 60.02 Hz at the 30 fps target.
