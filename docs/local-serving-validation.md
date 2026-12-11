# Local serving validation — 2026-10-13

The native Mac loader and LAN transport replace the production GitHub downloader. Shader and preview requests use `CatalogSource`; shipping Swift sources contain no URLSession downloader or public URLs. Bonjour resolution forces multicast DNS-SD, numeric destinations must be private or link-local on the discovered interface, and certificate verification disables network fetching.

## Original local-serving checks

- Shared core: 106 tests executed, two opt-in performance tests skipped, zero failures. This run enabled real LAN Bonjour testing and supplied the local authoring repository.
- All 23 indexed authoring scenes loaded, assembled, compiled, rendered, and animated natively. Supplied preview bytes and SHA-256 hashes were checked. No authoring scripts ran.
- Directory tests cover assembly order, material helpers, collections, discovery metadata, attribution comments, canonical revisions, manual publication, bad-file rollback, persisted copied snapshots, path allowlists, and concurrent reload/download leases.
- Real TLS tests cover connection-derived matching codes, approval, rejection, credential persistence, revocation, and changed keys. Protocol tests cover bounds, malformed messages, interrupted transfers, cancellation, and serialized binary exchanges. Public-address rejection, multicast-only resolver flags, and disabled certificate fetching are asserted.
- Physical Apple TV: 37 unit tests and three UI regressions passed, including first-launch retry, offline error handling, and unchanged playback/focus during an updated catalog.
- Mac UI: four relevant tests passed, covering folder selection, manual reload, invalid-preview rollback, bookmark restoration after relaunch, cached-update retry, renderer error recovery, and collection filters without interrupting playback. Tests used isolated bundle IDs to avoid migrating the existing development app's sandbox container while changing its signing identity.
- Both app targets built successfully. Mac development signing uses a stable Apple Development identity so Keychain items remain accessible across builds. Swift Certificates is restricted to macOS.
- The final signed Mac app restored its configured authoring folder and playback, and reported **Serving shaders on the local network**. Its production identity and approvals use a stable namespace separate from development prototypes and isolated tests.

## Reliability and viewer recovery fix pass

Comments #1–#13 are implemented on the local-serving branch. Protocol v1, the 16-session limit, approval-code comparison, atomic publication, cached playback, and 40-/64-character revisions remain supported. Sleep/wake consolidation (#14) and reload performance work (#15) are deferred.

- Shared core on Mac: 133 tests executed, four opt-in authoring/performance tests skipped, zero failures. `HOLODECK_LAN_TEST=1` enabled the real Bonjour/TLS discovery, pairing, saved-credential reconnect, and asset exchange test.
- Shared core on tvOS 27 simulator: 119 tests executed, three opt-in tests skipped, zero failures. Mac-only server and directory tests are excluded on tvOS.
- TV app on simulator: all 41 unit tests passed. The full 20-test UI run passed with its physical-LAN opt-in skipped; the added Control Center pairing regression also passed separately. The final two Control Center checks cover pairing continuity and browsing focus.
- Physical Apple TV **Arrowhead**, tvOS 26.6: all 41 unit tests passed. Control Center was opened and dismissed during pending pairing; the same code remained afterward. The browsing-focus Control Center check also passed. Pairing continuity uses a controlled transport whose code changes whenever a channel is recreated, with actual tvOS lifecycle transitions. Existing production LAN coverage above is from the original local-serving pass.
- Mac UI: 19 distinct tests passed across the full run and focused reruns, including both new regressions for startup selection errors deferred during reload and renderer errors without a folder. Two existing window-preference tests could not read the isolated app's sandbox preference file (Cocoa error 257 / `EPERM`). Native full-screen and Escape checks were skipped under their existing opt-in requirements. The Mac suite is therefore not reported as fully passing.

Resolver tests repeat duplicate-result and completion/cancellation races 20 times and assert one address lookup with exact handle disposal. Client tests control browser generations and callback order, discovery gaps, pairing, chooser grace/cancellation/return, legacy credential decoding, persistent revocation, explicit pin repair, reconnect backoff, and canceled lifecycle transitions. Independent setup-waiter cancellation repeats 20 times. Unknown legacy and unavailable current revisions fail only their request; the next head request succeeds with the same connected generation.

Server tests use real TLS sockets and an injected clock to reclaim all 16 unauthenticated slots after five minutes despite repeated `hello`, expire approval without polling, and retain healthy approved idle sessions. Close, revoke, and shutdown release publications across reloads. A gated read completes after closure to verify that finalization drains it before releasing its lease, preventing an orphaned lease from appearing afterward. Preview tests verify immediate connection-driven retries, independent cancellation, ordinary cooldown, and existing permanent image-validation suppression. Forced-refresh tests publish a newer revision during a held pass, coalesce overlapping force requests, drain work after failure, and cancel the viewer without canceling service-owned work.

App checks use `HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests`; production builds omit it. This isolates app and test targets without changing embedded dependency identifiers. Mac native-app and preferences helpers derive the app identifier from the test bundle. Core commands do not need the suffix.

```sh
HOLODECK_LAN_TEST=1 swift test --package-path HolodeckCore
xcodebuild -project Holodeck.xcodeproj -scheme HolodeckMac \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
  HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests test
xcodebuild -project Holodeck.xcodeproj -scheme Holodeck \
  -destination 'platform=tvOS Simulator,name=Apple TV 4K (3rd generation)' \
  -parallel-testing-enabled NO HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests test
```

Physical Mac Keychain identity-reset/chooser recovery and silent power-loss/keepalive cleanup were not performed in this pass. Controlled identity/pin recovery, the keepalive settings (30 seconds idle, 10 seconds between probes, three probes), deadline cleanup, and lease release have automated coverage; hardware power-loss detection remains a manual check. No deployment or publishing was performed.

## PR #14 publication, focus, and test reliability fixes

Reload now verifies existing publication manifests and every copied source/preview before reuse. A damaged copy is replaced by a same-volume atomic swap under the catalog actor. Swap failures preserve the existing directory; marker failures preserve the previous current revision and allowlist. Regression cases cover corrupt, missing, oversized, and mismatched-manifest assets, intact reuse, failed swaps and marker writes, staging cleanup, and leases retained across further reloads.

The empty local TV picker recognizes its controls as valid restored focus and remembers the last focused local control when UIKit clears focus during Control Center. The new UI regression uses controlled pairing with an empty catalog, focuses **Check for Scene Updates**, and verifies both that focus and the pairing code after returning. It performs no real discovery or credential access.

Mac preference tests use a DEBUG-only inspection launch to expose saved viewer-frame keys from the app's own persistent defaults domain. Inspection constructs no viewer/library/renderer model, disables frame autosaving, and reports only versioned frame data through accessibility. The runner rejects malformed snapshots and mismatched bundle IDs instead of opening the app's sandbox plist. The two previously blocked persistence tests now pass, including geometry restoration, implicit non-persistence, cleanup, and preservation of the live frame. The canceled-refresh waiter test now waits for removal before admitting its replacement waiter.

- Mac shared core: 139 tests executed, five opt-in checks skipped, zero failures.
- Shared core on tvOS 27 simulator: 119 tests executed, three opt-in checks skipped, zero failures.
- TV app on tvOS 27 simulator: all 42 unit tests passed; the complete 22-case UI suite passed with its physical-LAN opt-in skipped. All three Control Center checks passed in that full run.
- Complete Mac UI suite: 24 tests executed, two skipped, zero failures. Native full-screen and renderer-alert Escape checks require permission to post physical input and were skipped under their existing gates; all other 22 tests passed, including both previously blocked persistence tests.
- Focused Mac preferences/inspection checks: four tests passed, zero failures.
- Real Bonjour/TLS pairing and saved-credential reconnect, plus native loading/compilation of the local authoring library: both focused checks passed.
- Shutdown/refresh-waiter synchronization: 500 consecutive repetitions passed using a temporary test wrapper, removed afterward.
- Both app targets built in Debug through their complete test runs and separately in Release. The inspection launch flag and accessibility identifier are present in the Debug Mac executable and absent from Release. Xcode checks ran sequentially against shared DerivedData.

The first new focus-test attempt incorrectly pressed Select after the empty picker had opened automatically, activating **Change Mac**. After correcting that setup, the test exposed UIKit clearing focus during Control Center; retaining the last local control fixed that behavior. The final focused regression and complete TV run both passed. No physical-device installation, minimum-OS runtime check, merge, or deployment was performed in this pass.

Server admission was explicitly excluded from this fix pass. The shared 16-session pool and timeout policy are unchanged. Unapproved peers that continue sending accepted requests can occupy all slots until the absolute five-minute deadline, preventing an approved TV from reconnecting; completely idle initial reads time out after 30 seconds. This availability finding remains unresolved. No protocol, credential, revision-format, or storage migration changes are included.

## Catalog error classification and request bounds — 2026-10-13

An unpublished directory catalog now reports `CatalogError.invalidResponse` for a head request. Viewer error wording remains platform-specific. Client payload-size validation runs after a complete exchange, so exceeding an individual request's limit fails that request without canceling its connection or changing the connected state or generation. Exchange, framing, protocol, and authorization failures retain the existing teardown and connection identity check; an oversized frame rejected before its payload is consumed still disconnects.

Three new regressions cover the unpublished head, a complete head response exceeding its request limit followed by a successful request on the same connection, and an injected oversized exchange failure that cancels the connection and publishes disconnection. Before the implementation changes, the first two tests failed as expected and the exchange teardown test passed.

- Focused directory, client recovery, protocol, and viewer-session suites: 71 tests executed, two opt-in checks skipped, zero failures.
- Complete Mac shared core: 142 tests executed, five opt-in checks skipped, zero failures. The skipped checks require real LAN access, a supplied authoring library, or release profiling.
- Debug tvOS 27 simulator app build: succeeded with `HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests`; the built app identifier is `me.haroldmartin.Holodeck.RecoveryTests`.

```sh
swift test --package-path HolodeckCore \
  --filter 'DirectoryCatalogTests|LocalCatalogServerTests|LocalClientRecoveryTests|CatalogNetworkTests|ViewerSessionTests'
swift test --package-path HolodeckCore
xcodebuild -project Holodeck.xcodeproj -scheme Holodeck \
  -destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE' \
  -derivedDataPath DerivedData/TVLocalServing -disableAutomaticPackageResolution \
  HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests build
```

Server admission and deadlines remain unchanged; the availability limitation above remains deferred. This pass ran no app UI tests, physical-device installations, or opt-in LAN/authoring/profiling checks. No protocol, credential, or storage migration changes are included.

## Original physical LAN check

An Apple TV 4K running tvOS 26.6 discovered the Mac's advertised service, resolved it locally, completed TLS pairing, showed the same six-digit code as the Mac settings view, and downloaded the real 23-scene authoring library after clicking **Approve**. The default scene played successfully. Relaunch restored cached playback and reauthenticated to the remembered Mac without another approval.

A second physical run stopped the Mac server after the remembered-host reconnect. The TV reported disconnection, then relaunched and played the cached default scene with the server unavailable. Both physical LAN UI runs passed.

The opt-in physical test uses real production transport and runtime Metal compilation, with isolated test Keychain credentials and disk storage. On this TV, its system profile picker had to be dismissed before Holodeck could become active. Discovery now starts from the foreground lifecycle; with no usable cache, the TV opens the picker to make connection and approval states visible.

## Remaining device checks

The router-level WAN-blocked test was skipped at the user's request. Physical permission denial/recovery, Mac sleep/wake, and minimum macOS 15 runtime checks remain manual release checks. Automated privacy/error mapping, revocation, TLS pinning, and offline-cache tests do not substitute for testing those OS and router behaviors.

Run instructions and test opt-ins are in [the local shader library workflow](shader-catalog-workflow.md).

## Publication integrity, responsiveness, and viewer recovery — 2026-10-13

This follow-up starts from `f41d8b0`, after generated-preview work merged. Local 64-character publication revisions now bind normalized manifest metadata as well as asset hashes. Directory restoration rejects altered metadata and mismatched manifest revisions. Directory and local-client sources also identify local publications internally, so poisoned viewer snapshots are not activated and the repaired snapshot can be downloaded again under the same revision. Healthy offline snapshots and legacy 40-character commit revisions remain supported. Invalid local snapshots require a reachable Mac to recover; their existing files are replaced on successful refresh, without a storage-format migration.

Reload preparation, staging writes, hashing, and existing-publication verification run on one serial I/O queue. Candidate revisions are retained while verification suspends the catalog actor; current head and asset requests continue during that work. Installation, marker writes, allowlists, and leases advance on the actor without suspension. Startup and subsequent maintenance reclaim only abandoned `stage-<UUID>` directories, exclude active stages, and retry logged deletion failures. Resolved filesystem paths identify stages so `/var` and `/private/var` aliases cannot cause active work to be removed. Transfer bounds are shared, and the final encoded manifest is checked against the 2 MiB limit before installation. The regression includes normalization expanding a valid 500-scene input beyond that bound, plus an exact encoded-size boundary.

Enabled local previews retry integrity failures at 30, 60, 120, 240, and then 300-second intervals. Visible TV cards and Mac previews retain their retry loops through same-revision/same-hash repairs. Descriptor validation, hashing, cancellation, and permanent suppression for other sources remain covered. Empty local TV pickers freeze the remembered control across inactivity and ignore incidental restoration callbacks until that control regains focus. Refresh waiters leave the actor registry before their caller completes; cancellation/completion races run 100 iterations while shared downloads continue.

The DEBUG preferences interface supports refresh without relaunching. Its schema-2 snapshot includes actual model/library construction and server-start-attempt counters. The runner validates those fields, asserts zero lifecycle activity during inspection and refresh, and polls expected persisted frame transitions for up to 10 seconds at 250-millisecond intervals. Malformed snapshots fail immediately. The inspection flag, refresh identifier, and lifecycle type name are absent from the Release Mac executable.

Checks executed:

- Focused directory, local publication integrity, cancellation, preview recovery, client recovery, protocol, viewer-session, and generated-preview tests: 104 executed, two opt-in skips, zero failures.
- Complete Mac core suite: 163 executed, six opt-in skips, zero failures. Skips cover release profiling, real Bonjour/LAN access, and supplied authoring/rendering checks.
- Complete tvOS 27 simulator core suite: 130 executed, three opt-in skips, zero failures. With the added executable product, the package test scheme is `HolodeckCore-Package`; the library-only `HolodeckCore` scheme has no test bundles.
- TV app unit suite: 43 tests, zero failures, including visible-card repair and forced wrong-control restoration.
- Complete TV UI suite: 22 executed, one physical-LAN opt-in skipped, zero failures. All Control Center regressions passed, including Select after returning to the empty picker.
- Focused Mac preferences/inspection suite: five tests, zero failures, covering persistence, cleanup, lifecycle counters, schema validation, and deterministic delayed-visibility/timeout polling.
- Complete Mac UI run: 26 executed, two physical-input opt-in skips, five failures. Logs included native window interruptions and an event-synthesis timeout. The five failing folder-selection, alert, reopening, and held-reload cases all passed in a subsequent isolated six-test run, which also reran the preferences polling test. All 24 non-skipped Mac UI cases passed across these runs; the original complete run is not reported as passing.
- Both app targets built in Debug through their test runs and in Release. App checks used `HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests`; built Debug app identifiers were verified as `me.haroldmartin.Holodeck.RecoveryTests` and `me.haroldmartin.HolodeckMac.RecoveryTests`.
- `git diff --check` passed. Server admission/deadline, transport framing, and package/public product API changes were excluded.

The optimized profile uses the same 256-scene fixture with 1 MiB generated preview bytes and three warm unchanged reloads. The baseline ran before production edits, with the profile fixture added to `f41d8b0`. Baseline reload durations were 803/836/972 ms; head-request p50/p95/max during reload were 0.052/196.039/222.825 ms. The final profile recorded 938/998/1005 ms and 0.044/0.094/0.816 ms respectively. This demonstrates serving responsiveness, not an overall reload-speed improvement: median reload duration increased from 836 to 998 ms in these samples. The final run included Mac UI activity, so these single-machine timings are not a throughput acceptance threshold.

Reproduction commands used for the final checks:

```sh
swift test --package-path HolodeckCore \
  --filter 'DirectoryCatalogTests|LocalCatalogServerTests|LocalPublicationIntegrityTests|CatalogCancellationTests|PreviewRecoveryTests|LocalClientRecoveryTests|CatalogNetworkTests|ViewerSessionTests|ShaderPreviewTests'
swift test --package-path HolodeckCore
HOLODECK_PROFILE=1 swift test --package-path HolodeckCore -c release \
  --filter DirectoryReloadPerformanceTests
# Run from HolodeckCore:
xcodebuild -scheme HolodeckCore-Package \
  -destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE' \
  -derivedDataPath ../DerivedData/TVCoreRecovery -disableAutomaticPackageResolution \
  -parallel-testing-enabled NO test
# Run app commands from the repository root:
xcodebuild -project Holodeck.xcodeproj -scheme HolodeckMac \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData/MacLocalServing \
  -disableAutomaticPackageResolution -parallel-testing-enabled NO \
  HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests test
xcodebuild -project Holodeck.xcodeproj -scheme Holodeck \
  -destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE' \
  -derivedDataPath DerivedData/TVLocalServing -disableAutomaticPackageResolution \
  -parallel-testing-enabled NO HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests \
  -only-testing:HolodeckTests test
xcodebuild -project Holodeck.xcodeproj -scheme Holodeck \
  -destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE' \
  -derivedDataPath DerivedData/TVLocalServing -disableAutomaticPackageResolution \
  -parallel-testing-enabled NO HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests \
  -only-testing:HolodeckUITests test
xcodebuild -project Holodeck.xcodeproj -scheme HolodeckMac -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData/MacReleaseRecovery \
  -disableAutomaticPackageResolution HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests build
xcodebuild -project Holodeck.xcodeproj -scheme Holodeck -configuration Release \
  -destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE' \
  -derivedDataPath DerivedData/TVReleaseRecovery -disableAutomaticPackageResolution \
  HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests build
```

Unsupported-volume repair behavior remains unchanged: there is no rename fallback or recovery journal. The 16-session pool and five-minute unauthenticated deadline remain unchanged, with the previously documented availability limitation deferred. No standalone focus cleanup for comment 11, credential migration, physical-device installation, live LAN/authoring validation, merge, or deployment was performed in this pass.

## Shader requests validation

Validated on 2026-10-14 with Xcode 27, macOS 27.0.1, the tvOS 27 simulator and the connected physical Apple TV “Arrowhead.” The implementation adds unsandboxed personal Mac execution, durable request journals, authenticated independent control traffic, staged publication, TV input/clarification/status/activation, and native-resolution 30 fps performance observation.

| Check | Result | Coverage |
| --- | --- | --- |
| Mac and tvOS builds | Passed | Bundled rendering tool, request UI, transport, renderer capture and telemetry compile. |
| Core suite with GPU and authoring opt-ins | Passed, 179 cases (5 opt-in skips) | Existing catalog/network/session behavior, new request validation/ownership/idempotency/scheduling/recovery and source-bound capture contracts; all 23 current authoring scenes compile/render natively. |
| Disposable Git worker tests | Passed, 18 cases | Edits, creation, named/unlisted targets, approximations, no-op, clarification/resume, technical/visual repair, helper coverage, data-only attribution, scope rejection, dirty-checkout preservation, push races, post-push recovery, deleted context, stale performance evidence, exact CRLF source hashes, and creation identity across activation repairs. |
| Real Codex/image/schema smoke | Passed | Official CLI 0.162.1, authenticated ChatGPT account, explicit `gpt-6.1-sol`, High reasoning, native image input and structured output. |
| Real request execution against a local bare remote | Passed | Request `1E99DC4D-83AF-4DFA-AB63-A90D445557B5` changed Plasma to a warm palette, passed independent technical/GPU and timed image review, committed/pushed `bbdbf8647fc6c0f6334f6c3ef7b2a4fc80a0e7d1`, installed the immutable publication and completed after activation acknowledgement. Evidence was retained under `/tmp/holodeck-live-request-v2`. No production push occurred. |
| Authenticated TLS control integration | Passed | Unapproved requests are rejected; approved submissions retain device ownership and asset framing; revocation cancels queued work. |
| Mac Requests window | Passed | Explicit setup UI, queue detail, queued cancellation, retained record/log access and manual deletion. |
| TV request UI | Passed | Native text entry, captured frame, lock over playback, suggested clarification, no-op completion, and gallery return. |
| Physical Apple TV request smoke | Passed | Native text entry, Metal screenshot capture, lock, frame confirmation and continued playback using an isolated test catalog and deterministic control peer in a separate `.ShaderRequests` test app. The device needed waking; a first Select event was retried after focus settled. |

The physical UI test, real TLS integration and real Codex/Git publication test exercise separate boundaries. A complete paired physical-TV → real-Codex → hosted-push round trip has not been claimed. Shader FPS on physical hardware is evidence for future optimization, not a publication gate. OS sleep/crash paths have checkpoint and recovery tests; forced physical power-loss testing and older supported OS versions remain unverified.

The previously installed Codex launcher lacked its platform binary. Reinstalling its original version exposed a revoked signing certificate; the current official 0.162.1 installation launches and authenticates successfully. The authoring checkout was preserved. Its native tool/preview migration is committed on its feature branch, while its existing main branch retains the previous workflow. Setup deliberately rejects enabling automation until that work is on `origin/main`, the checkout is clean, and an explicit model has been verified.

On tvOS the public Metal drawable interface lacks presentation callbacks/timestamps. The implemented performance counter estimates delivered updates by consuming GPU-completed frames on display ticks, counting at most one update per tick. GPU duration is reported separately. It does not measure the compositor's exact presentation time; this platform limitation is documented in the implementation reference and README.

## Raw-byte publication integrity and recovery — 2026-10-14

Implemented on `codex/apple-tv-shader-requests`, starting from clean `d3b704d`, preserving its request prepare/install/discard APIs and generated previews. Local transport is version 2 without negotiation. Local manifest schema 2 omits `sourceRevision`; the revision is SHA-256 of the exact final encoded bytes, checked against the 2 MiB bound. Consumers verify those bytes before decoding or sanitizing and derive the internal source revision. Local snapshot format 2 stores the original manifest bytes and sources, without a duplicate decoded manifest. Older or invalid local snapshots are deleted; removal failures are logged and never activate rejected data. Both apps must update, and older local caches require an updated reachable Mac to repopulate. Pairing credentials and generated-preview caches remain intact.

Source kind is immutable and required at construction; request wrappers preserve kind and availability. Storage providers now supply removal. Cold restoration is a shared service-owned operation on a serial worker, and directory restoration shares reload verification while retaining inspected revisions and serializing installation. Stage ownership uses UUID names, including after moves through symlink paths. Maintenance scans run once at startup and before each preparation; final cleanup removes only the operation's own stage. Enabled local transfer-integrity failures retain capped backoff, while hash-valid undecodable PNGs are terminal. Active directional navigation overrides pending empty-picker restoration. DEBUG preferences schema 3 carries an acknowledged refresh generation with one ten-second polling budget and stale-generation timeout diagnostics.

Executed validation:

| Check | Result |
| --- | --- |
| Initial focused integrity, worker, directory, preview, cancellation, protocol and client recovery regressions | 81 executed, 2 opt-in skips, zero failures. Later restoration/stage tests are included in the full suite below. |
| Final complete macOS core suite | 187 executed, 11 opt-in skips, zero failures. Includes raw unknown fields, discarded discovery, alternate float spellings, changed bytes, exact size bounds, old-cache deletion, same-revision recovery, healthy offline caches, shared/cancelled cold loads, worker responsiveness, symlink stage keys, scan counts and cancellation cleanup. |
| Complete tvOS simulator core suite | 140 executed, 3 opt-in skips, zero failures; finalized with `TEST SUCCEEDED`. Xcode's post-test diagnostic collector timed out after 600 seconds. Test-only semaphore gates also produced QoS warnings. |
| Final TV app unit suite | 44 tests, zero failures, including user-navigation ownership, remembered focus across another interruption, and visible-card corruption recovery. An earlier run had one startup-check/injected-catalog race; the helper now awaits initial refresh before injection. |
| Focused Mac preferences suite | 5 tests passed initially. The subsequent seven-case rerun passed all six preferences/frame cases with the final strict deadline reader; its folder case still failed before the bookmark fix below. |
| Complete TV UI run | 24 total: 21 passed, 1 physical-LAN opt-in skip, 2 failed. Clarification focus timed out, and the request-input test terminated unexpectedly. Both request cases passed in an isolated two-test rerun. All 23 non-skipped cases passed across runs; the original full run did not pass. All Control Center/pairing regressions passed in the full run. |
| Complete Mac UI run | 27 total: 24 passed, 2 physical-input opt-in skips, 1 failed. The folder case was interrupted after XCTest stalled symbolizing a failed assertion; the app itself was idle. The six preferences/frame cases passed on rerun, and the folder/reload/bookmark/preview-fallback case passed after the resolver fix. All 25 non-skipped cases passed across runs; the original full run did not pass. |
| Debug/Release integration | Both apps built in Debug through tests and in Release. Checks used `HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests`; app identifiers were verified. Inspection flags, refresh control identifier, lifecycle type and inspection text type were absent from the final Release Mac executable. |
| Diff checks | `git diff --check` passed. Server admission/deadlines and generated-preview implementation were unchanged. |

The app matrix exposed three integration problems already present on this branch. Copying a top-level `Resources` directory made the tvOS resource bundle fail signing; a disposable copy signed after renaming that directory. The package now copies the Python worker file directly, and its bundle lookup/availability test follow that layout. Release TV code referenced DEBUG-only `UITestConfiguration`; fixture preferences selection is now DEBUG-gated. Mac library selection saved regular bookmarks but restored them with security-scope options; resolution now matches the stored format. The folder UI assertion is scoped to the viewer so a Settings button cannot satisfy it. No Python worker behavior, request APIs, credentials, publication swap fallback or recovery journal changed.

Optimized profiles used the same 256-scene fixture with approximately 1 MiB previews, three unchanged reloads and three disk restorations. The baseline was captured before production edits. Baseline reloads were 902/1376/914 ms; final reloads were 870/984/932 ms. Head-request p95 during reload was 0.861 → 0.086 ms. Disk-restoration median was 174.855 → 181.597 ms, while concurrent head p95 was 139.846 → 0.090 ms. Viewer cold-load median was 18.339 → 14.155 ms; its concurrent actor-query median was 18.269 → 0.013 ms. These samples demonstrate responsiveness, with a modest directory-restoration duration increase. The final profile overlapped app UI activity and is not a throughput threshold.

Commands executed (repository root unless noted):

```sh
swift test --package-path HolodeckCore --filter 'CatalogWorkerRecoveryTests|LocalPublicationIntegrityTests|DirectoryCatalogTests|LocalCatalogServerTests|PreviewRecoveryTests|LocalClientRecoveryTests|CatalogNetworkTests|CatalogCancellationTests'
swift test --package-path HolodeckCore
HOLODECK_PROFILE=1 swift test --package-path HolodeckCore -c release --filter DirectoryReloadPerformanceTests
# From HolodeckCore:
xcodebuild -scheme HolodeckCore-Package \
  -destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE' \
  -derivedDataPath ../DerivedData/TVCoreRecovery -disableAutomaticPackageResolution \
  -parallel-testing-enabled NO test
xcodebuild -project Holodeck.xcodeproj -scheme Holodeck \
  -destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE' \
  -derivedDataPath DerivedData/TVLocalServing -disableAutomaticPackageResolution \
  -parallel-testing-enabled NO HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests \
  -only-testing:HolodeckTests test
xcodebuild -project Holodeck.xcodeproj -scheme Holodeck \
  -destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE' \
  -derivedDataPath DerivedData/TVLocalServing -disableAutomaticPackageResolution \
  -parallel-testing-enabled NO HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests \
  -only-testing:HolodeckUITests test
xcodebuild -project Holodeck.xcodeproj -scheme HolodeckMac \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData/MacLocalServing \
  -disableAutomaticPackageResolution -parallel-testing-enabled NO \
  HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests test
xcodebuild -project Holodeck.xcodeproj -scheme HolodeckMac -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData/MacReleaseRecovery \
  -disableAutomaticPackageResolution HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests build
xcodebuild -project Holodeck.xcodeproj -scheme Holodeck -configuration Release \
  -destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE' \
  -derivedDataPath DerivedData/TVReleaseRecovery -disableAutomaticPackageResolution \
  HOLODECK_TEST_BUNDLE_SUFFIX=.RecoveryTests build
```

Targeted UI reruns selected the two TV request cases and the seven Mac folder/preferences/frame cases; Mac reruns enabled test timeouts with 120/180-second default/maximum allowances. Logs are retained at `/tmp/holodeck-v2-*`, including baseline/final profiles, full suites, reruns and final builds. Cross-instance coordination remains deferred. No live LAN, physical-device, authoring/GPU opt-in, real Codex/Git execution, credential migration, push, merge or deployment was performed in this pass.

## Shader request publication and recovery fixes

Validated on 2026-10-14 after the PR #18 comment triage. Host Git commands bypass hooks without changing repository configuration, and the complete committed file hashes/modes must match the verified candidate. Repair attempts retain their own commit identity separately from prior publications. Pristine baseline checks distinguish infrastructure failures from unlimited candidate repair. Revocation/operational cleanup is serialized and durable; failed cleanup unlocks TV browsing while blocking Mac readiness. Automatic performance submissions retain their capture guard through acknowledgement. The Gallery instruction grammar is corrected.

| Check | Result |
| --- | --- |
| Immutable PR snapshot Core suite with native GPU and authoring opt-ins | 190 tests, 5 opt-in skips, zero failures; all 23 current scenes compiled/rendered. Pending catalog-size edits/cases were excluded. Log: `/tmp/holodeck-request-fixes-pr-core.log`. |
| Shared-workspace Core suite with native GPU and authoring opt-ins | 197 tests, 5 opt-in skips, zero failures; all 23 current scenes compiled/rendered. Includes the pending catalog-size cases. |
| Disposable Git worker regressions | 29 passed: hook/config preservation, exact new/staged/CRLF bytes, filter mismatch rejection, legacy repair cleanup, lost repair push acknowledgement, newer-main recovery, baseline/host/GPU outages, repeated genuine defects and push races. |
| Deterministic recovery scheduling | Three gated process/cleanup tests repeated ten times: 30 passes. Covers revocation during teardown, pending-cleanup restart and operational cleanup failure. |
| Mac Requests UI | Passed queued cancellation, retained evidence access and record deletion; final Mac app/tool build passed. |
| TV simulator | Both Input/clarification flows passed, and the controlled capture/acknowledgement test passed after more than a full slowdown observation interval. Final TV build passed. |
| Real authenticated Codex and local publication | Passed: request `82D366CC-4D76-41A7-89B3-5AAEC29CD9F5`, implementation and fresh independent timed-image review, technical/GPU/macOS/tvOS validation, exact commit verification, local push, immutable installation and activation acknowledgement. Commit `228f1adc0c826e029d849636afa5e3a46e3cccf8`. |

Actual before/after Plasma images were inspected and the independent source/image-bound verdict passed at 0, 3 and 10 seconds. This live run used a freshly seeded `/tmp/holodeck-request-fixes-live` checkout and local bare origin; no production shader push occurred. Evidence and logs remain there and under `/tmp/holodeck-request-fixes-*`. Physical TV validation remains the earlier isolated smoke test; it was not repeated for these fixes.

The local cache-identity fixture correction is included in this follow-up. The byte-count expectation and renamed `CatalogRequest` fixture remain with the separate pending catalog-size work; that work and the authoring migration were preserved. The paired transport/wire types remain unchanged; the Mac model reads pending cleanup separately from terminal TV status.

## Catalog and request correctness acceptance — 2026-10-14

The `codex/catalog-size-diagnostics` follow-up preserves strict schema-2 identity and unlimited shader-defect retries. It adds bounded descriptor-relative reads, durable marker protection, ignored-file backup/restoration, separate Git tree and workspace verification, execution-scoped interruption, owned cleanup recovery/detachment, selective preview requirements, attributable delivery repair, and display-aware performance evidence. Terminal failures remain terminal while cleanup blocks checkout mutations.

- Python worker suite: 42 tests passed against disposable repositories and command fixtures. Cases include ignored additions/modifications/deletions and backup failures, restart/clarification cleanup, unrelated CRLF and clean/smudge transformations, filter-hidden edits, executable-mode settings, transformed publication inputs, submodules, candidate signals/timeouts, baseline failures, preview coverage and clean-main bootstrap.
- Full Mac core suite: 218 tests executed, 11 opt-in skips, zero failures. Gated lifecycle cases cover interrupted preparation, quick resume, orphan ownership ordering, corrected cleanup paths, detachment, descendants retaining a scheduling slot, stderr draining, and forced shutdown of a descendant holding an output pipe. Filesystem cases cover symlinks, special files, path replacement, growing inputs, exact limits, shared-component UTF-8 diagnostics, and failed/cancelled cold restoration followed by trimming.
- Focused TV simulator tests passed for actual controller delivery classification and capture/acknowledgement submission exclusion. Capture, refresh and control failures do not report shader defects; missing outputs and output activation failures do.
- All three focused Mac UI checks passed: recovery path editing/retry/detachment with retained evidence, folder reload/rollback/bookmark restoration, and queued cancellation/retained records.
- Debug Mac and tvOS simulator app builds passed. `git diff --check` passed.

Commands: `python3 -B tools/test_shader_requests.py`, `swift test --package-path HolodeckCore`, and focused `xcodebuild test` selections for `HolodeckMacUITests` and `HolodeckTests`. Logs for this pass are `/tmp/holodeck-worker-final.log`, `/tmp/holodeck-core-final.log`, `/tmp/holodeck-mac-ui-final.log`, `/tmp/holodeck-tv-tests.log`, and `/tmp/holodeck-{mac,tv}-final-build.log`.

This acceptance pass did not rerun real Codex, authoring/GPU opt-ins, physical-device or live LAN checks. No legacy-cache migration, performance-only refactoring, push, PR, merge or deployment is included.


## PR #21 correctness follow-up acceptance — 2026-10-15

This pass supersedes the ignored-file protection policy in the 2026-10-14 record above. Ignored files are outside host enforcement: no inventory, backup, fingerprint, restoration or cleanup, including legacy checkpoint references. Existing backups remain until request-record deletion. Actual publication inputs must still be present in the verified candidate and committed tree; ignored inputs are rejected before pushing and never force-added.

- Python worker suite: **47 tests passed**, zero skips or failures, against disposable repositories and command fixtures. New coverage includes ignored additions/changes/deletions through clarification, success, failure and restart, nested repositories and special files, ignored host outputs without repair, omitted publication inputs, acknowledged detached-owner setup, dirty/foreign checkout rejection, failed setup retaining ownership, and bootstrap waiting for the checkout lease. The lease regression also passed separately after preventing fixture bytecode generation.
- Full core suite: **229 tests executed, 11 explicit opt-in skips, zero failures**. Focused request regressions cover interrupted owner A ahead of cleanup B, process-group retirement and simulated PID reuse, failed reconciliation/retry and stale completion, durable detachment despite an invalid marker, record deletion/restart and path-alias reuse, startup recovery/cleanup before bootstrap and ordinary work, forced rebuild coalescing, rollback, cancellation, preparation interruption, and setup interruption before exit observation. Cadence checks cover 24/25/30-fps targets, fractional 59.94 Hz, 50/60/120 Hz, positive/negative jitter including the 0.01-Hz boundary, and measurement resets; the final expanded boundary assertions also passed separately.
- Focused Mac UI: **all four tests passed**. These cover cleanup path repair and detachment retaining evidence, reconciliation recovery/retry without pending cleanup, manual reload/rollback/bookmark restoration and warnings surviving a journal update, and queued cancellation/record deletion. Initial runs exposed silently ignored malformed process markers and a fixture-directory mismatch: the UI runner is sandboxed while the app uses ordinary user storage. Malformed markers now expose recovery, and an explicit Debug-only fixture directory lets both processes inspect the same journal/evidence. The four checks were rerun successfully with that setup.
- Focused TV simulator: **both tests passed**: `testDeliveryReportsOnlyOutputDefectsAndRetriesTransientFailures` and `testPerformanceSubmissionGuardSpansCaptureAndDelayedAcknowledgement`.
- Final Debug builds for **both HolodeckMac and Holodeck** passed. `git diff --check` passed. Generated triage reports were removed from tracking under the corrected `reviews_triage/` ignore entry; local copies were retained.

Commands: `python3 -B tools/test_shader_requests.py`; `swift test --package-path HolodeckCore`; focused `swift test --filter` request/cadence runs; `xcodebuild -project Holodeck.xcodeproj -scheme HolodeckMac -destination 'platform=macOS' -parallel-testing-enabled NO -skipPackageUpdates test` with the four named Mac UI selections; the Holodeck scheme with `-destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE'` and the two TV selections; and explicit `build` actions for both schemes.

Logs: `/tmp/holodeck-followup-worker.log`, `/tmp/holodeck-followup-core-full.log`, `/tmp/holodeck-followup-cadence-test.log`, `/tmp/holodeck-followup-lease-test.log`, `/tmp/holodeck-followup-mac-tests.log`, `/tmp/holodeck-followup-tv-tests.log`, and `/tmp/holodeck-followup-{mac,tv}-build.log`.

The 11 skipped core checks comprise three profiling tests (`HOLODECK_PROFILE`), one live Bonjour/TLS test (`HOLODECK_LAN_TEST`), two supplied-authoring tests (`HOLODECK_AUTHORING_FIXTURE`), the real Codex publication test (`HOLODECK_REQUEST_FIXTURE_CONFIG`), and four GPU opt-ins (`HOLODECK_GPU_TESTS`). Physical-device testing was not rerun. Strict schema-2 verification, queued-only cancellation, unlimited genuine shader-defect retries, pushed-commit preservation and network compatibility remain covered. Legacy migration, the separate symlink-OID refactor (#9) and performance optimization work (#15) remain deferred. PR #21 had already merged and its branch had been deleted before this pass. The follow-up is committed and pushed on `codex/catalog-size-diagnostics` for [PR #22](https://github.com/hbmartin/Holodeck/pull/22), with a link from #21; no history rewrite, merge or deployment was performed in this pass.


## PR #22 recovery failures and detached-checkout identity — 2026-10-15

Implemented against `main` at `a7e0f9f`, including the merged PR #23 authoring-tool changes. Blocking reconciliation and cleanup failures now settle publication callers with a sequenced, typed local error while retaining a separate session-local retry intent. Successful recovery schedules one publication before ordinary queued work; forced rebuilding, suspension and caller cancellation preserve the intended behavior. An operational automatic-attempt failure remains visible for explicit retry. Disabling requests, detachment and checkout replacement clear the remembered intent.

Detached setup now requires the original canonical repository path and, when recorded, the checkout identity, alongside the existing request/journal proof. Copies and actual moves cannot reuse the acknowledgement; aliases remain supported. Successful verification consumes only matching acknowledgements. Owned-cleanup relocation remains supported. Journal/network formats, strict schema-2 verification and the ignored-file policy are unchanged.

| Check | Result |
| --- | --- |
| Python worker suite | **53 tests passed**, no skips or failures. Includes copied/moved checkouts with identical IDs and owner markers, alias reuse and missing ownership proof. |
| Focused Swift regressions | **44 request tests executed, one opt-in skip, no failures**, followed by a passing native-worker automatic dirty-checkout failure regression. The final full run includes all 45 request tests. Coalesced-waiter and stale-reconciliation races each repeat three times, with deterministic gates and bounded backstops. |
| Full core suite | **239 tests executed, 11 opt-in skips, no failures**. Covers owner/remaining cleanup failure, automatic publication ordering and force semantics, suspension, cancellation, operational failure without loops, explicit retry, disable/detach/replacement, publication rollback, copied-checkout rejection, unrelated acknowledgement retention, restart/record deletion, alias reuse and moved-checkout cleanup. |
| Focused Mac recovery/settings UI | **Seven tests passed**, no skips or failures. Three new cases verify prompt error/spinner completion, automatic preparation retaining the original error through lease contention, visible automatic failure followed by explicit rebuild, and successful recovery preserving an unrelated bookmark diagnostic. Four existing recovery, settings, manual reload/warnings and request-record cases also pass. |
| Existing TV delivery tests | **Both passed**: `testDeliveryReportsOnlyOutputDefectsAndRetriesTransientFailures` and `testPerformanceSubmissionGuardSpansCaptureAndDelayedAcknowledgement`. |
| Final Debug app builds | **HolodeckMac and Holodeck (tvOS Simulator) both passed**. `git diff --check` passed. |

The Mac UI regression exposed selectable native error text retaining its earlier contents after the model received the new failure. Both error views now recreate that text when the diagnostic changes; the failure/explicit-retry case passed again in the final seven-test run. UI fixtures use Xcode's direct Git binary because the sandboxed test runner cannot invoke the `/usr/bin/git` developer-tool shim. Temporary observation traces were removed before final validation.

Commands: `python3 -B tools/test_shader_requests.py`; focused `swift test --package-path HolodeckCore --filter ShaderRequestTests` and native-worker selections; `swift test --package-path HolodeckCore`; `xcodebuild -project Holodeck.xcodeproj -scheme HolodeckMac -destination 'platform=macOS' -parallel-testing-enabled NO -skipPackageUpdates test` with the seven individual Mac UI selections; the Holodeck scheme with `-destination 'platform=tvOS Simulator,id=73CAAA2D-7B80-420F-B33F-EF4B8F036AAE'` and the two named TV selections; and explicit `build` actions for both schemes.

Logs: `/tmp/holodeck-recovery-worker.log`, `/tmp/holodeck-recovery-focused.log`, `/tmp/holodeck-recovery-native-error.log`, `/tmp/holodeck-recovery-core-final.log`, `/tmp/holodeck-recovery-mac-ui-final.log`, `/tmp/holodeck-recovery-tv-tests.log`, and `/tmp/holodeck-recovery-{mac,tv}-final-build.log`.

The 11 skipped core checks are three profiling tests (`HOLODECK_PROFILE`), one live Bonjour/TLS test (`HOLODECK_LAN_TEST`), two supplied-authoring tests (`HOLODECK_AUTHORING_FIXTURE`), one real Codex publication test (`HOLODECK_REQUEST_FIXTURE_CONFIG`), and four GPU opt-ins (`HOLODECK_GPU_TESTS`). Physical-device testing was not rerun. No merge or deployment is included.


## Shader request reliability acceptance — 2026-10-16

Worker teardown now has a five-second graceful deadline and a five-second escalation deadline, independent pipe drains, process birth identities and durable validation descendant evidence. Cleanup quarantines owned type obstructions before restoring tracked files. Publication metadata rejects links and special files; checkout-lock contention fails promptly. A teardown failure retains its journal and prevents checkout reuse.

Recovery uses operation-owned maintenance leases and the exact failed journal/configuration. Canonical original paths and compatible known IDs define one checkout. This supersedes earlier acceptance notes permitting owned-checkout relocation: restore its original location or detach it and select a fresh clean checkout. Verification persists the canonical path, so retargeting a selected alias cannot relocate ownership. Historical detached records without live ownership proof do not disable an enabled checkout. Failed reconciliation refuses new TV submissions while retaining accepted jobs.

Publication uses a dedicated immutable event stream. Failures survive a subsequent preparing state and resolve after successful publication, verification or detachment. Cancel Library Preparation settles manual and automatic callers without cancelling queued requests. Renderer failures are classified before requesting source repair, and 60.02 Hz now selects a 30 fps cadence.

The bundled checker is the published [v1.1.0 artifact](https://github.com/hbmartin/HolodeckShaderCheck/releases/tag/v1.1.0), source commit `0a430fefc522bc462a9369abd7a92d255f534f13`, SHA-256 `191c0f276d724202dc78bfcd5bd042d9e651b6886db57c3901bd8ca3d4bea537`. The downloaded release checksums and lock were verified. Compilation and GPU-only validation each receive 600 seconds; candidate nonzero exits, signals and timeouts repeat the same stage on pristine baseline. Compiler probes occur once per SDK with 30 seconds, and each compilation has 60 seconds. The native wrapper replaces itself with isolated configured Python.

| Check | Result |
| --- | --- |
| Python worker suite | 60 passed. Includes tracked directory/FIFO/symlink-parent quarantine, ignored/external evidence preservation, metadata FIFOs, symlink blob IDs, immediate lock contention, stage budgets, exit-2 baseline classification and actual descendant timeout termination. |
| Full core suite | 253 executed, five explicit opt-in skips, zero failures with `HOLODECK_AUTHORING_FIXTURE` and `HOLODECK_GPU_TESTS=1`. Includes a real native-wrapper timeout and signal test, a valid isolated-checker canary with checkout Python and ignored bytecode, orphan birth-identity verification and unrecorded-descendant evidence retention. |
| Publication/recovery races | Deterministic gates and bounded polling cover detach, overlapping work, active cancellation and stale completion. Failure/preparing/success delivery and active publication cancellation each repeat ten times. |
| Canonical ownership | Three focused final tests passed for setup interruption, detached alias reuse and persistent original-path binding after alias retargeting. |
| Mac recovery/publication UI | Five passed: automatic failure/retry, unrelated bookmark-error preservation, immediate lock contention/rebuild, unmanaged bookmark initialization and deferred startup selection errors. |
| Real Mac authoring/GPU integration | Both supplied-authoring core tests and four native GPU regressions passed. All 23 indexed scenes compiled, rendered and animated. Checker validation passed for 66 assets and seven GPU profiles; the packaged app CLI also passed GPU-only validation. |
| Checker release | 73 local tests passed with real-library and GPU integration. Linux Python 3.9 and 3.15 CI and the tagged release pipeline passed, including library integration and packaged artifact verification. |
| App builds | Mac app packaging and generic tvOS device compilation passed. The required checker resource bundle is asserted during packaging; dependency bundles remain included. |

Commands include `python3 -m unittest discover -s tools -p test_shader_requests.py`; `HOLODECK_AUTHORING_FIXTURE=/absolute/library HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore`; focused ownership tests; the five selected `HolodeckMacUITests` through `xcodebuild test`; `xcodebuild build` for HolodeckMac and generic tvOS with signing disabled; checker `tools/run_tests.py --gpu`; and separate actual `library validate ROOT --compile` and `--gpu-only` commands.

Local logs: `/tmp/worker-reliability-final-3.log`, `/tmp/holodeck-full-integration-final.log`, `/tmp/holodeck-canonical-ownership-final.log`, `/tmp/holodeck-mac-ui-tests-final.log`, `/tmp/holodeck-mac-package-verified.log`, `/tmp/holodeck-tv-build.log`, `/tmp/checker-complete-integration.log`, `/tmp/checker-metal-validation.log`, `/tmp/checker-gpu-validation.log` and `/tmp/holodeck-packaged-checker-gpu.log`.

The remaining five core skips are three profiling checks, live LAN/TLS and real Codex publication. Physical-device and tvOS simulator execution were not performed; the installed CoreSimulator runtime is incompatible with this Xcode. Bulk hashing optimization, checksum-to-execution hardening and automatic checkout relocation remain excluded.

## PR #26 recovery and correctness follow-up — 2026-10-17

Implemented from merged PR #26 (`f6ddb4d`). Recovery now persists a versioned sidecar independently of creative records, with the exact journal, optional authoritative checkout and intended continuation. A teardown failure preserves resumable patches and published delivery results. Detachment disables requests and persists pending intent before stopping processes; records and acknowledgements become detached only after termination succeeds. Restart discovers process evidence in detached-record journals. Successful operator recovery resumes eligible work when enabled and awake, or finishes a pending detachment. Unknown checkout targets remain journal-specific repair errors, and damaged optional configuration does not block otherwise safe reconciliation. Legacy ownership inspection is asynchronous, bounded and repeated after failure.

Native and Python supervisors reassess temporary registry gaps at completion, signal verified birth identities once per termination phase and retain unresolved final evidence. Repeated TERM/INT cannot interrupt Python cleanup a second time. Native post-exit waiting blocks between observations within the shared ten-second teardown budget. A syntax-compatible isolated bootstrap rejects unsupported Python before parsing the worker.

Folder loading, accepted configuration and publication share one service lease. Rebuild and Verify await pending selection; rejected selection preserves the prior publication and a failed preference rollback becomes durable recovery. Settings associates catalog failures with their represented diagnostic so approval/revocation errors cannot hide independent catalog alerts. Known Metal pipeline-interface diagnostics become typed source defects; resource and unknown driver failures remain transient. Root aliases remain accepted, interior links remain rejected and an opened reader stays pinned if its alias is retargeted. Checker v1.1.0, validation deadlines, original-path binding and ignored-file isolation are unchanged.

| Check | Result |
| --- | --- |
| Python worker suite | **62 passed**, no skips or failures. Includes repeated TERM/INT during real worker cleanup and natural settlement of an unrecorded descendant. |
| Full shared Swift suite | **269 executed, six explicit opt-in skips, zero failures**, with real authoring and GPU integration enabled. Includes actual Metal source that compiles but fails pipeline linking, positive/negative pipeline classification, exact recovery continuations, two-phase detachment/restart, damaged snapshots, repeated legacy migration and transactional selection/rollback. |
| Concurrency coverage | Resume-after-teardown, temporary registry settlement, selection-lease exclusion, active waiter cancellation and publication state races repeat ten times with gates or bounded backstops. Existing negative coverage retains genuinely unresolved process evidence. |
| Optimized supervision and native CLI tests | **Seven passed** in Release. Idle post-exit supervision measured **28.8 observations/second and 1.3% of one CPU core**, below the 50/second and 20% limits. The six CLI tests resolve the active Debug/Release executable and cover actual native signal/timeout behavior and isolated-checker canaries. |
| Actual native checker | Separate Release CLI `--compile` and `--gpu-only` invocations passed for **66 assets**, with **seven GPU profile checks** in the GPU-only stage. |
| Focused Mac UI | **Seven passed**, no skips or failures. Covers post-startup folder selection followed by Rebuild, independent catalog alerts alongside approval/revocation errors, bookmark/configuration agreement, automatic failure/retry, unrelated bookmark-error preservation, exact-journal recovery and manual reload/rollback/bookmark restoration. |
| Mac Release packaging | **Succeeded** for arm64 and x86_64 with signing disabled. The embedded CLI verified its pinned artifact and reported checker **1.1.0**. |
| tvOS app and test compilation | Generic tvOS device **build-for-testing succeeded** with signing disabled, including the added pipeline-defect/resource delivery cases. Runtime execution was unavailable because the installed CoreSimulator framework is incompatible with Xcode. |

The UI pass exposed an existing memory-pressure callback inheriting MainActor isolation while executing on a global queue. The crash report identified that callback; it is now explicitly `@Sendable`, and the full seven-test selection passed afterward. Rebuild is also available for a selected folder before request verification. Eight final focused core regressions passed, including direct Verify and Retry Recovery diagnostic forwarding.

Commands: `python3 -m unittest discover -s tools -p test_shader_requests.py`; `HOLODECK_AUTHORING_FIXTURE=/absolute/library HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore`; `HOLODECK_PROFILE_WORKER=1 swift test -c release --package-path HolodeckCore --filter 'ShaderLibraryToolTests|ShaderRequestTests.testPostExitSupervisorIdleCPUAndPollBudget'`; the seven named Mac UI tests through `xcodebuild -scheme HolodeckMac test`; the Release native CLI with separate `library validate ROOT --compile` and `library validate ROOT --gpu-only` invocations; `xcodebuild -scheme HolodeckMac -configuration Release -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build`; and `xcodebuild -scheme Holodeck -destination 'generic/platform=tvOS' CODE_SIGNING_ALLOWED=NO build-for-testing` (both app commands use `-project Holodeck.xcodeproj -disableAutomaticPackageResolution`).

Logs: `/tmp/holodeck-followup-worker.log`, `/tmp/holodeck-followup-full.log`, `/tmp/holodeck-selection-final.log`, `/tmp/holodeck-python-signals.log`, `/tmp/holodeck-idle-release.log`, `/tmp/holodeck-followup-final-regressions.log`, `/tmp/holodeck-followup-checker-compile.log`, `/tmp/holodeck-followup-checker-gpu.log`, `/tmp/holodeck-followup-ui-verified.log`, `/tmp/holodeck-followup-mac-release.log`, `/tmp/holodeck-followup-tv-build.log` and `/tmp/holodeck-followup-packaged-checker.log`.

The six full-suite skips are three catalog/reload profiling checks, the separately executed optimized worker profile, live LAN/TLS and live Codex publication. Real authoring loading/compilation/rendering and all four native GPU regressions ran. No checker release, physical-device installation, automatic ownership relocation, merge or deployment is included.

## Ownership, bounded templates and coordinated checker adoption — 2026-10-17

This pass starts from Holodeck `4acd63b`, checker `0a430fe` and the library's existing bootstrap-integrity branch `f012575`. The reviewable changes cover exclusive cancel-and-drain detachment and child supervision; selection, publication and correlated diagnostics; checker template correctness/performance; and coordinated release adoption. Template editing remains forbidden to request agents. Root aliases, interface 1, authoring schema 1, legacy recovery journals and retryable migration remain supported. Native verification remains local; both checker and library CI run CPU checks on Linux.

Checker [v1.1.1](https://github.com/hbmartin/HolodeckShaderCheck/releases/tag/v1.1.1) was released from exact source commit `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`. Downloaded release checksums, the complete zipapp source inventory and its bytes were checked against that clean commit. The released zipapp was copied unchanged into Holodeck, and both consumer locks record SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`. The installed wheel also validated the library in an isolated environment. Actual worker identity verification succeeded with the Release native executable and the updated library without launching a request or publication.

The checker creates one disposable fixture from declared dependencies using descriptor-based no-follow reads. Template instances reuse validated inventory, provenance and SDK probes. Ignored previews and checkout contents are not recursively copied; binaries and reference originals retain their bytes. Only reserved ID/name placeholders are substituted in defined text inputs, preserving compiler macros. Structural tests cover fixture/probe reuse and bounded copying; CI does not assert elapsed time.

On the same local library, the old bundled checker took 0.02685 s without templates and 0.59631 s with templates. Checker 1.1.1 took 0.06193 s and 0.11964 s respectively, including its now-shared base provenance audit. Added template time fell from 0.56946 s to 0.05771 s, a **89.9% reduction**; total validation time fell **79.9%**. These are local measurements, not portable timing guarantees.

Confirmed checks:

- Full shared Swift suite: **278 executed, six opt-in skips, zero failures**, with real authoring and GPU integration enabled. The skipped worker profile ran separately in Release; live LAN, live Codex and three unrelated catalog profiles were not run.
- Release native resource/launch tests and worker idle profile: **eight passed**. Tests invoke the built executable and packaged resources, reject stale/missing/incompatible installations with specific diagnostics, and bound subprocess lifetime with descendant cleanup. Idle supervision measured 33.5 observations/s and 2.4% of one CPU core.
- Full Python worker suite: **70 passed**, no skips or failures (409.4 s), including late forks, genuine unresolved descendants, closed/idle pipes, repeated termination, transient registry gaps, PID birth checks, 750 retired identities, capacity evidence, large buffered input, observation failure classification, strict checker pairing and long quarantine paths.
- Checker CPU coverage: **80 passed** on Python **3.9** and **3.15**; GPU-enabled checker coverage: **81 passed** locally. Checker release and Linux CI succeeded. The library adoption Linux CPU jobs also passed on both versions.
- The released artifact compiled **66 assets plus shader/snippet templates** for **macOS and tvOS** locally. Its separate native `--gpu-only` run passed **seven profile checks**.
- **Ten distinct Mac UI regressions passed** across focused runs: exact recovery/detach, failed selection followed by rebuild, bookmark initialization, same-folder local rebuilding, cached startup after bookmark rejection, correlated and unrelated diagnostics, automatic publication retry, lock contention and unrelated bookmark-error preservation. Initial attempts exposed outdated alert/disabled-button expectations and one OS permission-dialog interruption; corrected tests and focused reruns passed. The earlier failing combined runs are not reported as passing.
- The final **tvOS Release simulator build succeeded** for arm64 and x86_64. Debug Mac build and generic tvOS device build-for-testing also succeeded; simulator and physical-device execution remain unavailable/not performed as described below.
- The final **Mac Release package built successfully** for arm64 with signing disabled. Its embedded native CLI and bundled resource installation reported the expected checksum-verified artifact identity and checker version **1.1.1**.

Local logs use `/tmp/holodeck-fixes-*`, including `core-final.log`, `worker-verified.log`, `release-profile.log`, `checker-final39.log`, `checker-final315.log`, `checker-final-gpu.log`, `released-compile.log`, `released-gpu.log`, `mac-ui.log`, `mac-ui-final.log`, `mac-ui-resolved.log`, `mac-ui-accepted.log`, `mac-release-build.log` and `tv-release-build.log`.

The installed CoreSimulator framework (1171.7) is older than this Xcode's required build (1174.9.2), so tvOS simulator execution is unavailable. No physical-device runtime checks or live Codex requests ran in this pass. The primary managed installation was not replaced or enabled; deployment still requires draining requests and switching the matching app/tool and library pair before verification and enablement.

## Remaining worker, Detach and app-state races — 2026-10-20

This follow-up starts from main `15a4e77` and keeps checker 1.1.1 and both checker locks unchanged. The three commits cover retained-work/Detach safety, retained session supervision, and app state/diagnostics. Detach reserves and persists intent before draining, checks scheduled cleanup ownership before destructive launch, and rescans canonical journal targets after draining. Quarantine persists each UUID-to-original-path mapping before moving its file.

Captured commands and streaming Codex launches now share a gated, registered session supervisor. It stays alive through descendant settlement and reports actual command status over a separate channel. Verified work receives TERM once and KILL after five seconds, with a ten-second settlement deadline. Unknown identities after anchor loss and unresolved external pipe ownership retain recovery evidence. Registry reads use the same bounded no-follow regular-file reader; failed writes cannot bypass known-process termination. Darwin enumeration uses cached libproc, and both observation paths retry transient enumeration failures three times at 250 ms intervals. Captured and streaming I/O share explicit nonblocking input offsets, including Python 3.9, whose `communicate()` retry implementation otherwise stops writing buffered input. Shared deadlines use the OS monotonic clock because Python 3.9 on macOS assigns `time.monotonic()` a different origin in each process.

Startup proposals and explicit reloads share selection ordering; Verify waits for their accepted configuration. Final worker retirement emits Disable Requests eligibility. Native identity probes each receive 30 seconds, with separate startup, timeout, malformed-response and mismatch errors. Coalesced catalog refreshes retain every explicit correlation ID until task completion; anonymous callers cannot erase them. Alert regressions count actual presentations and use bounded inverted expectations.

Confirmed checks:

- Full Swift core with real authoring/GPU opt-ins: **285 executed, six opt-in skips, zero failures**. All 23 local scenes compiled, rendered and animated. The skipped worker profile ran separately; live LAN, live Codex and three unrelated catalog profiles were not run.
- Release packaged-resource/native-launch tests and supervision profile: **nine passed**. Native idle supervision measured approximately 30 polls/s and 1.6% of one CPU core. The final packaged retained-supervisor profile measured 1.55% for supervisor/command processes and 0.09% for its parent over 15.2 seconds. These local measurements are observations, not CI timing assertions.
- **Full Python worker suite: 83 passed on Python 3.9.6 and 83 passed on Python 3.15.0**, with no skips, failures or errors. Each interpreter ran four disjoint partitions; the resulting unique test names were checked against the complete suite to confirm no omitted or duplicated cases.
- Process regressions cover successful unsampled late helpers, forks during termination, ignored TERM, control closure, supervisor crashes, escaped pipe holders, PID birth checks, malformed/symlink/FIFO evidence, capacity and write failures, 750 retired identities, large buffered input, transient/persistent observations and operational-versus-candidate diagnostics.
- **Five selected Mac UI tests passed**, including startup Verify ordering, rejected bookmarks with cached serving, folder reload/rollback, correlated alert absence and unrelated alert presence. Tests use the isolated `.RecoveryTests` application. Test presentation/selection hooks are excluded from the Release executable.
- **46 tvOS simulator app unit tests passed**. The available tvOS 27 simulator executed successfully in this pass, superseding the earlier unavailable-runtime note. Physical-device and TV UI execution were not performed.
- **Both Release app builds passed**: Mac arm64 and tvOS simulator arm64/x86_64, with signing disabled. The final Mac package's worker bytes match source and its retained supervisor settles a late helper. Its embedded CLI reports the unchanged checksum-verified checker identity and checker version 1.1.1.
- The packaged checker compiled **66 assets plus shader/snippet templates for macOS and tvOS** locally. A separate Mac GPU run passed **seven profile checks**.

Early verification exposed a control-channel completion race, Python 3.9 buffered-input loss, incompatible per-process clock origins and a native-enumeration test stub that lacked the birth-identity API. Those issues were corrected before the final runs. Superseded failed/interrupted runs are not reported as passing.

Commands include `HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore`; the full Python worker suite under `/usr/bin/python3` and Python 3.15; Release `ShaderLibraryToolTests`, native observation retry and idle-profile selections; the five selected `HolodeckMacUITests`; tvOS `HolodeckTests`; Release builds of both schemes; and packaged native `library artifact-info`, `library info`, `library validate --compile` and `library validate --gpu-only`.

Evidence logs use `/tmp/holodeck-races-*`: `core-clock-final.log`, `worker39-finalpart{0,1,2,3}.log`, `worker315-finalpart{0,1,2,3}.log`, partition `result.json` summaries, `release-clock-final.log`, `ui.log`, `tv-unit.log`, `mac-clock-final.log`, `tv-release.log`, `package-clock-final.log`, `native-compile.log` and `native-gpu.log`.

No live request, physical-device installation, primary app replacement, enabling of requests, checker release, library-lock change, merge or deployment occurred. A later rollout must drain requests before installing the matching native host and bundled worker. Linux checker/library CI remains unchanged.

PR automation: both Socket security checks passed. SonarCloud’s quality gate remains red on five S8707 CLI-path findings in registry persistence/removal. At the reviewed commit, the native host supplies journal arguments from its private Application Support request directory and UUID job IDs (`MacRequestsModel`, `ShaderRequestService.folder`, `RequestWorkerProcess.run`); TV request text and Codex output do not supply these arguments. Temporary names are generated UUIDs and registry basenames are fixed. These findings were triaged as false positives at this trust boundary, with target/HEAD evidence stored by the PR triage workflow. Scanner findings/rules were not dismissed or suppressed; reviewer disposition remains open.

## Per-command supervision settlement follow-up (2026-10-20)

This pass starts from PR #30's merged tree, `22dd0a8`, and retains one supervisor per command. The shared runtime is packaged as `shader_processes.py` beside `shader_requests.py`; isolated worker launches explicitly disable bytecode writes so imports do not add cache files to installed resources. Both files must come from the same app build. Checker bytes and both checker locks remain unchanged.

One settlement engine handles ordinary exit, exceptional exit and Python orphan cleanup. It observes again after signalling/persistence before claiming group quiescence, then retires the owner last. Supervision format 2 adds a session UUID, increasing revisions, a tagged clock, independent process-settlement proof and a pipe-drain acknowledgment. Pending pipe evidence is durable before execution; a failed attempt to record a pipe failure cannot erase that barrier. Older disk status cannot replace newer channel status. Known-only owner crashes can finish cleanup without falsely requiring checkout recovery; a missing command exit status remains an operational failure.

Darwin deadlines use `CLOCK_UPTIME_RAW`, excluding sleep and sharing native `systemUptime`'s domain. Python cross-process tests run under both supported interpreters; a direct Python/Swift probe also placed native uptime between the two Python readings. Simulated sleep and exhausted-budget tests cover the selected clock and inherited deadlines. Untagged version-1 deadlines are not compared against the new clock. Native live and orphan fallback inherit the remaining budget rather than starting another ten seconds.

Native observations and retries run outside ownership locks. Cancellation returns while enumeration is gated, logging continues, retired roots retain uncertainty about unfamiliar descendants, and cached sessions cannot suppress TERM after their owner disappears. Owner retirement requires a fresh quiescent snapshot. Persistent observation failures retain their original diagnostic even if subsequent cleanup succeeds.

Correlation-only updates preserve the presented failure's identity and actions. Repeated automatic checks also preserve an existing unresolved failure; changed explicit owners, dismissal, retry or recovery establish a new occurrence. Alert eligibility reads current correlation metadata. Well-formed unsupported checker versions/interfaces receive compatibility guidance, separately from malformed locks and launch faults.

Validation completed in this pass:

- **99 Python worker tests passed on Python 3.9.6 and 99 on Python 3.15.0**, with no skips, failures or errors. Three disjoint partitions per interpreter were checked against the complete manifest: 99 unique names, no omissions or duplicates. Added coverage includes the post-fsync fork window, channel/disk ordering, pre-launch EOF/stop, lost owners, failed pipe-evidence persistence, directory-sync gating, buffered streaming readiness, control resets, failed supervisor birth establishment and bounded durable writes.
- **Full shared Swift suite: 295 executed, six opt-in skips, zero failures**, with real authoring and GPU integration enabled. Native regressions include paused enumeration, persistent failures followed by successful settlement, stale session maps, inherited live/orphan deadlines, unknown descendants of retired roots, and missing packaged runtime resources. A legacy fixture now waits for observed descendant exit with a bounded backstop instead of assuming a fixed sleep is sufficient.
- **Seven selected Mac UI tests passed**, including both new presented-alert correlation cases, positive unrelated alerts, bounded duplicate-alert absence, startup Verify ordering, rejected bookmarks with cached serving and immediate rebuilding of an accepted folder.
- **46 tvOS 27 simulator app unit tests passed**, with no skips or failures.
- **Fourteen Release resource/native-supervision/profile tests passed**, followed by two packaged launch tests after the final startup guard. The native idle profile measured about **30.4 polls/s and 1.10% of one CPU core**.
- **Both Release app builds passed**, with signing disabled. Both Mac resource-bundle copies of each worker file match source exactly, and the packaged native tool passed artifact-info, checker-info and a read-only selected-library identity comparison. No requests were enabled.
- The unchanged packaged checker compiled **66 assets plus shader/snippet templates for macOS and tvOS**. The separate Mac GPU run passed **seven profile checks**.

Startup measurements use `tools/profile_shader_supervision.py --baseline 22dd0a8 --worker PATH_TO_RELEASE_BUNDLED_WORKER`. Both artifact trees are copied unchanged onto the same temporary filesystem before comparison; recorded hashes match the final packaged files. Each comparison uses the same interpreter, 31 warm short-command samples and five 18-Git-command fixtures. Timings were collected during concurrent validation and are local observations, not CI timing assertions:

| Measurement | Python 3.9.6: PR #30 → follow-up | Python 3.15.0: PR #30 → follow-up |
| --- | --- | --- |
| Short command median | 236.2 → 158.4 ms | 149.5 → 83.4 ms |
| 18-command fixture median | 3397.5 → 2764.5 ms | 2195.3 → 1531.1 ms |
| Atomic evidence replacements per command | 7 → 5 | 7 → 5 |
| Fsync calls per command | 14 → 10 | 14 → 10 |
| Interpreter launches per command | 2 → 2 | 2 → 2 |
| Reaped-child CPU during a 15-second idle command | 1.39 → 1.02% | 0.94 → 0.83% |
| Parent CPU during the same idle command | 0.09 → 0.04% | 0.10 → 0.05% |

The per-command interpreter lifetime is intentionally retained. The optimization removes worker-only imports, replaces startup polling with readiness/SIGCHLD wakeups and batches compatible directory syncs without removing execution or completion barriers.

Evidence uses `/tmp/holodeck-final-*`: `accepted{39,315}-{0,1,2}.log`, matching manifests/status logs, `process-regressions.log`, `core-accepted.log`, `ui-complete.log`, `tv-tests.log`, `tv-test-summary.json`, `gpu.log`, `benchmark{39,315}.json`, `release-audited.log`, `package.log`, `mac-package.log` and `tv-package.log`. Metal compilation is also recorded in `/tmp/holodeck-settlement-metal.log`. The full-core skips cover three unrelated catalog profiles, the separately run worker profile, live LAN/TLS and live Codex publication. Physical Apple TV execution, TV UI tests and live requests were not run. No live app replacement, enabling of requests, checker release, library-lock change, merge or deployment occurred; Linux checker/library CI is unchanged.

## PR #31 ownership and recovery follow-up (2026-10-21)

This follow-up starts from merged main `15aaf29` and keeps one supervisor per command. Its four commits cover independently verified ownership/evidence, worker-first cancellation, boot-aware settlement budgets, and native observation/control diagnostics with regression and benchmark evidence. Checker bytes, checker locks, Linux CI, template-edit restrictions and root-alias support are unchanged.

Missing or malformed registry data cannot erase a command birth identity retained in supervision status or memory. Both Python cleanup and native observation collect independently valid evidence before deciding what can be settled. Unverifiable static metadata and pipe completion use a distinct native evidence error: normal operations remain blocked, while explicit Detach can retain those markers after verified work retires. Live or unfamiliar descendants and failed group observation remain teardown failures. Detach also finishes draining when retirement returns an evidence-only error, preserving exact unpublished bytes in the same operation.

Cancellation first obtains the required fresh worker-group observation, then interrupts the worker without signalling commands underneath it. The worker's interruption handler owns command cleanup; native fallback takes over after the verified worker retires. TERM/KILL tracking, the five-second escalation and ten-second operation ceiling remain intact. Startup and context-manager cleanup preserve interruption identity and report cleanup problems separately, preventing ordinary failure-driven discard.

Supervision format 3 adds attempt UUID, boot identity, clock domain, start time and finite deadline metadata. A live handoff retains its remaining budget; a new recovery attempt gets a fresh bounded budget. Expired handoffs only verify final state and retain unresolved evidence. Formats 1/2 and legacy registries remain readable, but their raw deadlines are not inherited. Persisted deadlines with another/unknown boot or future start are not reused; an already-established local in-memory stop budget remains effective even if boot identity is unavailable.

Native group and birth observations use shared per-pass caches outside the ownership lock. State commits validate operation generation; signalling runs on a separate queue with final birth checks. Known supervisor anchors remain protected independently of stale delegation maps. Functional control channels continue accepting drain acknowledgments after unrelated supervision errors; unusable channels close explicitly. Pipe expiry is classified separately from process settlement even between sampling ticks.

Final validation:

- **111 worker tests passed on Python 3.9.6 and 111 on Python 3.15.0**, with no skips/errors/failures. Three partitions per version were checked against the complete manifest: 111 unique names, no omissions or duplicates. Worker/runtime hashes were unchanged throughout the final runs. The unlimited-repair regression also passed two additional runs on Python 3.9.
- **302 Swift core tests executed, six opt-in skips, zero failures**, with real authoring/GPU integration enabled. The worker profile ran separately in Release; three unrelated catalog profiles, live LAN/TLS and live Codex publication were skipped.
- **15 Release packaged-resource/native-supervision tests passed**, including a late helper, preserved interruptions, lock responsiveness, legacy evidence, budget identity and explicit Detach. Native idle supervision measured **30.2 polls/s and 1.11% of one CPU core**.
- **Four Mac UI recovery/request regressions passed**: queued cancellation, retained-files Detach, reconciliation retry, and publication recovery. **46 tvOS simulator unit tests passed**, with no skips/failures.
- **Both final Release app builds passed**, with signing disabled. Both Mac copies and the tvOS copy of each worker resource match source exactly; neither app contains Python bytecode caches. The packaged native artifact identity matches the selected library lock without enabling requests.
- The packaged checker compiled **66 authoring assets plus shader/snippet templates for macOS and tvOS**. The separate Mac GPU run passed **seven profile checks**.

Benchmark reproduction: `python tools/profile_shader_supervision.py --baseline 15aaf29 --interleave`, using each supported interpreter. Both artifact trees are copied unchanged to the same temporary filesystem. The comparison alternates baseline/current order across 31 short-command samples and five 18-Git-command fixtures; counts and 15-second idle CPU are measured separately. These are local measurements, not CI timing thresholds.

| Measurement | Python 3.9.6: PR #31 → follow-up | Python 3.15.0: PR #31 → follow-up |
| --- | --- | --- |
| Short command median (ms) | 135.0 → 135.3 | 68.4 → 68.0 |
| 18-command fixture median (ms) | 2406.4 → 2425.3 | 1213.7 → 1236.4 |
| Evidence replacements per command | 5 → 5 | 5 → 5 |
| Fsync calls per command | 10 → 10 | 10 → 10 |
| Interpreter launches per command | 2 → 2 | 2 → 2 |
| Idle reaped-child CPU | 1.47 → 1.48% | 1.07 → 1.09% |
| Idle parent CPU | 0.10 → 0.11% | 0.10 → 0.10% |

Development profiling caught an unnecessary 250 ms wait when context cleanup repeated an already-successful settlement. Context exit now forces a fresh observation immediately; a structural regression rejects empty-selector waiting after verified completion. Superseded development runs are not counted above, including an early Python 3.9 run with an unknown command outcome. The final unchanged-source suites and repeated repair checks passed. Exhausted-handoff tests assert the retained evidence and original budget while allowing the error subtype to reflect whether asynchronous retirement has actually been verified.

Evidence uses `/tmp/holodeck-pr31followup-*`: `accepted{39,315}-{0,1,2}` logs/manifests/results, `accepted-summary.json`, `verified-core.log`, `verified-release.log`, `ui.log`, `tv-summary.json`, `verified-{mac,tv}-package.log`, `package-proof.json`, `evidence-summary.json`, `benchmark{39,315}.json`, `metal.log` and `gpu.log`. The worker SHA-256 is `259fc8da7405c80faff82f30a8a2718f5a478df91344f9fa13d1dd2375908c4b`; the process runtime SHA-256 is `9a7a53ad683985f3093cdeb827100cce62d8df494902be9766c523578ed0b1d3`.

Physical Apple TV, TV UI, live LAN/TLS and live Codex publication were not run. No live installation replacement, request enablement, checker release or library-lock update occurred. A later rollout must drain requests before installing the matching host and worker.


## PR #32 follow-up: retained work, bounded retries, and verified launch (2026-10-24)

This follow-up starts at `fbc2dd3`, the merge of PR #32. Supervision faults now preserve unpublished work independently of whether processes settled. Requests, Verify, managed Rebuild, and cleanup share one automatic retry after verified settlement and exact-journal reconciliation. A second supervision fault pauses the operation for manual recovery. Cancellation, unresolved ownership or pipes, invalid evidence, and persistence failures do not trigger an automatic retry.

Worker failure events add optional `failureKind`/`retryable` fields; supervision format 3 also carries an optional retry disposition. Missing fields keep legacy compatibility. Persistence/capacity failures retain their manual-only disposition even when another error was recorded first. The bounded `worker-operation.json` journal records the operation UUID, mode and phase. Its UUID is also retained in the saved worker configuration, so a missing or mismatched retry journal cannot silently replenish the allowance. A pending retry can be resumed after reconciliation; an interrupted running retry requires manual recovery. Explicit manual recovery starts a new operation. The existing recovery format, legacy migration flag, process registry array, and supervision readers remain compatible.

The native Python bootstrap stays gated until the host verifies and durably records its birth identity. Cancelling or failing registration closes the gate before checkout code executes. Worker-root TERM grace uses its actual TERM attempt and is never backdated by a command's older budget. Orphan recovery leaves live commands untouched if their worker root cannot be verified; reuse and Detach remain blocked until ownership is repaired or retirement is verified. Both success and evidence-only retirement now require fresh post-signal observation. Registry and pipe failures retain separate diagnostic causes, and all orphan process operations use the injectable observation/signalling interface.

The supervisor retains partial control frames after unrelated internal errors. The worker's cancellation path preserves cleanup metadata for every BaseException cancellation and attempts command settlement even when supervision metadata cannot be decoded. Failed boot lookups can be retried; successful identities are cached. Idle native signal tasks and the duplicate escalation timer were removed, and failed evidence reads follow the 250 ms observation interval.

Final local validation:

- **117 worker tests passed on Python 3.9.6 and 117 on Python 3.15.0**, with no skips/errors/failures. The three manifests per interpreter contain all 117 unique cases without omissions or duplicates. Runtime hashes stayed unchanged throughout both full runs.
- **319 Swift core tests executed, six opt-in skips, zero failures**, with real authoring/GPU integration enabled. All 23 local scenes compiled, rendered and animated. The worker profile ran separately in Release; three unrelated catalog profiles, live LAN/TLS and live Codex publication were skipped.
- **21 Release packaged-resource/native-supervision tests passed**: seven native resource/launch checks and fourteen ownership, worker-mode retry, retry-journal, retirement and profiling checks. Native idle supervision measured **33.8 polls/s and 0.51% of one CPU core**.
- **Four selected Mac UI tests passed in the final run**. An earlier recovery-path run was interrupted when the Codex window took keyboard focus; explicit activation and a foreground check made the fixture deterministic before final validation. Covered cases include retained-files Detach, queued cancellation, recovery retry, and publication recovery/rebuild.
- **Both final Release app builds passed**, with signing disabled. Both Mac copies and the tvOS copy of each Python resource match source exactly; neither app contains bytecode caches. The packaged native artifact identity matches the selected library lock without enabling requests.
- The packaged checker compiled **66 authoring assets plus shader/snippet templates for macOS and tvOS**. The separate Mac GPU run passed **seven profile checks**.

Regressions cover full-worker patch preservation, corrupt supervision during interruption, all cancellation metadata, split control frames, retry exhaustion and restart/manual recovery, all four worker modes, cancellation/Detach before retry launch, missing/malformed retry metadata, gated startup, older peer deadlines, unidentified live workers, injected orphan identities, fresh final observations, combined evidence diagnostics, failed boot lookups, and idle/evidence-read scheduling. Existing late-helper, escaped-pipe, registry-capacity, PID-reuse and more-than-700-identities cases remain in the full suite.

Benchmark reproduction: `python tools/profile_shader_supervision.py --baseline fbc2dd3 --interleave`, separately under each interpreter. Baseline and current sources run unchanged on the same temporary filesystem, alternating across 31 warm short-command samples and five 18-command fixtures. Writes, fsyncs, launches and 15-second idle CPU are measured separately. These local observations were collected during validation; they are not CI timing thresholds or comparisons with earlier machines/runs.

| Measurement | Python 3.9.6: PR #32 → follow-up | Python 3.15.0: PR #32 → follow-up |
| --- | --- | --- |
| Short command median (ms) | 140.1 → 140.6 | 72.6 → 73.4 |
| 18-command fixture median (ms) | 2584.0 → 2574.0 | 1348.8 → 1348.8 |
| Evidence replacements per command | 5 → 5 | 5 → 5 |
| Fsync calls per command | 10 → 10 | 10 → 10 |
| Interpreter launches per command | 2 → 2 | 2 → 2 |
| Idle reaped-child CPU (%) | 1.006 → 1.046 | 0.649 → 0.667 |
| Idle parent CPU (%) | 0.045 → 0.042 | 0.041 → 0.051 |

Evidence uses `/tmp/holodeck-pr32-*`: `verified-python{39,315}-{0,1,2}` logs/manifests/results, `verified-python-summary.json`, `verified-core.log`, `verified-release.log`, `verified-ui.log`, `verified-mac-build.log`, `verified-tv-build.log`, `verified-package-proof.json`, `verified-benchmark{39,315}.json`, `verified-metal.log`, `verified-gpu.log`, and `verified-native-summary.json`. Development failures are not counted as passing runs: the dangling-link reader and orphan fixtures were corrected before final core validation, and the keyboard-focus UI failure is recorded above.

The worker SHA-256 is `014724c5b06ee79e98a1dfe7b1b26649535238636827725ea025db577ae0654d`; the runtime SHA-256 is `51457dc2ede3168b2c6751040c6edb27fb1f8519b994e267067482d24f2f6ca1`. No checker artifact or library lock changed. Physical Apple TV, TV UI, live LAN/TLS and live Codex publication were not run. The live installation and request settings were not changed; a later rollout must drain requests before installing the matching native host and bundled worker. Linux CI is unchanged.

## PR #33 follow-up: recoverable operations and isolated retry completion (2026-10-24)

The follow-up starts from merge commit `8f2a7a3` (the same tree reviewed in PR #33). Operation-journal format 2 records both configuration-binding states before replacement and replays only the recorded transition. Existing format-1 journals remain readable; unexplained legacy mismatches require explicit recovery after checkout ownership and process settlement are verified. Detach retains binding files and marker evidence in a durable UUID archive. Cleanup configuration corrections remain journaled until request records, preferences, and worker bindings converge.

Checker identity probes retain every supervision-error subtype, and oversized complete or incomplete control frames close their channel without starving process cleanup. Startup interpreter failures report their actual exit or signal and do not consume the supervision retry. Each attempt must supply its own completion event; catalog preparations belong to that attempt, while confirmed commit delivery remains deduplicated across the logical operation. Exact-journal recovery clears only its own reconciliation invalidation. Legacy PID/argv ownership behavior is unchanged.

The new regressions inject interruption at each durable binding boundary, reject unrelated transitions, repair legacy mismatches through the real service action, restore corrected tool paths from both initial and paused operations, and prevent configuration changes when intent persistence fails. They cover independent recovery entries, replaced checkout identities, resumable archives and dangling markers, late cancellation diagnostics, completion isolation in all four modes, interpreter exits at three startup gates, deterministic launch failure, and duplicate committed results.

Final local acceptance used frozen runtime sources; their hashes were checked before/after testing and against both Release apps. Python 3.9.6 and 3.15.0 each passed **119 unique worker tests**, with no skips. Swift core passed **340 tests with six opt-in skips**, including all 23 local scenes. Release passed **140 tests with one opt-in skip**, including seven native packaged-resource tests and the supervision profile. All four targeted Mac UI tests passed together using the isolated `.RecoveryTests` app identity. Both Release apps built successfully with signing disabled.

Core skips were three unrelated catalog performance probes, the worker profile (subsequently run in Release), live LAN/TLS, and live Codex publication. Release skipped only live Codex publication. Physical TV and simulator runtime checks were not run. No live installation, request settings, checker artifact, library lock, or CI configuration changed.

Both bundled copies of each worker file in the Mac app and the tvOS copy matched the source bytes; neither app contained `.pyc` files. Packaged `Worker.require_checker()` accepted the selected library identity. The unchanged checker compiled **66 authoring assets and shader/snippet templates for macOS and tvOS**; Mac GPU verification passed **seven profile checks**.

Supervision benchmarks compare merge `8f2a7a3` with this tree using the same interpreter/filesystem, alternating execution order, 31 warm short-command samples and five fixtures of 18 Git commands. Timings are local evidence, not CI assertions.

| Interpreter | Short command median, baseline → current (ms) | 18 Git commands median, baseline → current (ms) |
| --- | --- | --- |
| Python 3.9.6 | 192.468 → 192.834 | 2954.780 → 3011.385 |
| Python 3.15.0 | 75.752 → 75.620 | 1449.307 → 1474.808 |

Every managed-command fixture retained **two interpreter launches, five atomic replacements, and ten fsyncs**. A new logical-operation binding uses three durable transitions (pending binding, configuration, committed binding); those operation writes are separate from managed-command measurements. Structural tests verify that automatic retry performs exact-journal reconciliation without another full scan and that explicit invalidation still checks other journals.

| Interpreter | Idle parent CPU, baseline → current | Idle reaped-child CPU, baseline → current |
| --- | --- | --- |
| Python 3.9.6 | 0.059% → 0.054% | 1.185% → 1.292% |
| Python 3.15.0 | 0.048% → 0.043% | 0.965% → 0.701% |

The separate Release native teardown profile measured **30.30 wait polls/s** and **0.394% of one CPU core** in the supervising test process.

Reproduction commands:

```sh
/usr/bin/python3 -B tools/test_shader_requests.py
python3 -B tools/test_shader_requests.py
HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore
HOLODECK_PROFILE_WORKER=1 swift test --package-path HolodeckCore -c release --filter 'ShaderRequestTests|ShaderLibraryToolTests'
/usr/bin/python3 -B tools/profile_shader_supervision.py --baseline 8f2a7a3 --interleave
python3 -B tools/profile_shader_supervision.py --baseline 8f2a7a3 --interleave
```

## PR #35 follow-up: failure preservation and recoverable configuration repair (2026-10-25)

This follow-up starts from `f47afc6`, the merge of PR #35. Parsed worker failures survive reply errors, internal shutdown and stream retirement. Unexplained post-launch exits receive the supervision retry; deterministic startup and explicit operational failures remain terminal. A verified, actively owned retry can accept queued submissions from other TVs while retaining exclusive checkout execution. Unrelated recovery and restarted retries remain blocking.

Cleanup repairs record field-specific old/new configurations and operation IDs before changing bindings. Repository, Python and Git corrections preserve independently newer sibling/preferences values and every unrelated setting. Guided maintenance repair requires intact operation-target evidence and archives damaged bytes or symlinks without following them. Verified initial maintenance operations can be replaced after configuration changes; retry phases retain their stricter recovery rules. Pending Detach and configuration-repair intent survive worker completion.

The recovery store remains format 1 and operation journals remain format 2. Existing journals without the optional repair/diagnostic fields remain readable. Diagnostics keep an 8 KiB primary cause and the last eight distinct 2 KiB secondary causes, with full details appended to no-follow journal-local logs when possible. Encoding checks the entire 2 MiB store, removes optional diagnostic detail first and rejects oversized essential metadata without replacing the last good store. A serial writer performs ordered durable commits outside the service actor, skips unchanged bytes, coalesces progress and waits for critical acknowledgements. Persistence uncertainty blocks ordinary writes while permitting retained recovery evidence.

Frozen-source validation passed **362 Swift core tests with six opt-in skips**, including compilation/rendering/animation of all 23 local scenes. **162 Release tests passed with one opt-in skip**, covering service, persistence and installed-resource behavior. Python **3.9.6 and 3.15.0 each passed all 119 worker tests**, with no skips. The core skips were three unrelated catalog performance probes, the worker profile (run subsequently in Release), live LAN/TLS and live Codex publication; Release skipped only live Codex publication.

New regressions cover parsed-fault/reply races, unexplained exits, queued acceptance during an owned retry, field-specific sibling rebinding, failed/uncertain intent publication, referenced-record deletion, legacy missing participants, corrupt and dangling maintenance configuration, exact target rejection, interrupted binding replay, initial-operation replacement, and Detach intent surviving finalization. Storage regressions hold a recovery write while querying and stopping the service, verify retained patch bytes, assert ordered and unchanged writes, and exercise Unicode diagnostic bounds, capacity rejection and symlink-safe logs.

Release persistence profiling compares the actor source from merged PR #35 with the current service using the same native launch machinery and filesystem. Five samples per interpreter alternate baseline/current order, with 200 worker stage events followed by a clarification result. Counts include `journal.json`, `recovery.json` and `detached-checkouts.json`; unchanged operation/process evidence writes are excluded from both sides. Each metadata replacement fsyncs the file and parent directory. Results are local measurements, with structural write assertions in tests and no CI timing thresholds.

| Child interpreter | Fixture median, baseline → current | Service CPU median, baseline → current | Metadata replacements | Metadata fsyncs |
| --- | --- | --- | --- | --- |
| Python 3.9.6 | 412.604 → 205.520 ms | 0.278623 → 0.054610 s | 618 → 4 | 1236 → 8 |
| Python 3.15.0 | 250.370 → 73.034 ms | 0.213480 → 0.031876 s | 618 → 4 | 1236 → 8 |

The separate Release idle-supervision profile measured **33.48 polls/s** and **0.3623% of one CPU core**.

All **five isolated Mac UI tests passed**, including the new guided-repair case that retains exact corrupt configuration bytes. Both Release app builds passed with signing disabled. Both Mac copies and the tvOS copy of each Python resource match source, neither app contains bytecode caches, and the packaged worker accepted the selected library's checker identity. The packaged checker compiled **66 authoring assets plus shader/snippet templates for macOS and tvOS**; Mac GPU verification passed **seven profile checks** on Apple M2 Pro.

Final evidence is in `/tmp/holodeck-recovery-*`: `python39.log`, `python315.log`, `core-verified.log`, `acceptance-{release,ui,mac-build,tv-build,package,metal,gpu}.log`, `acceptance-{hashes,progress}.json`, and `profile-{39,315}.json`. Runtime/UI source hashes remained unchanged through the final native acceptance run. Development failures and the superseded Release run are excluded from these results.

Physical Apple TV, simulator runtime, live LAN/TLS and real Codex publication were not run. No checker artifact, library lock, Linux CI, live installation or request settings changed. A later rollout must drain requests before replacing the matching native host and bundled worker.

Reproduction commands:

```sh
/usr/bin/python3 -B tools/test_shader_requests.py
python3 -B tools/test_shader_requests.py
HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore
HOLODECK_PROFILE_WORKER=1 swift test --package-path HolodeckCore -c release --filter 'ShaderRequestTests|ShaderLibraryToolTests|RequestPersistenceTests'
python3 -B tools/profile_request_persistence.py --baseline f47afc6 --python /usr/bin/python3
python3 -B tools/profile_request_persistence.py --baseline f47afc6 --python /opt/homebrew/bin/python3
```

## PR #36 follow-up: persistence faults and recovery coordination (2026-10-25)

This follow-up starts at `aade843`, the merge of PR #36. Native settlement/evidence errors now take precedence over a parsed ordinary worker failure. The initiating diagnostic remains available separately, and `waitForExit()` preserves unverifiable ownership/evidence rather than permitting ordinary cleanup.

The service and serial writer share a generation-tagged storage fault carrying the initiating operation and affected files. Critical caller mutations retain accepted logical state and in-memory file before-images (including explicit absence), acknowledge only durable writes, and restore rejected submissions, answers and settings. Recovery/Detach intent and confirmed ownership/publication facts are independent of caller rollback. Storage recovery keeps ordinary scheduling blocked until restoration and accepted-state durability checks succeed; older completions cannot clear a newer fault. A bounded `storage-recovery.json` summary retains accepted-state hashes and diagnostics, never rollback bytes. After restart, unverifiable uncertainty requires explicit verification or manual journal repair. This is intentionally not a general durable transaction log.

Storage faults have a separate **Storage Recovery** row with **Retry Recovery** and **Open Recovery Journal**, including when no checkout recovery entry exists. Persistent faults promptly fail pending Rebuild waiters. Temporary critical commits register one deferred scheduling wakeup, without starting background reconciliation merely because initialization wrote metadata. Record deletion commits an optional pending-deletion record before touching its directory; advancing that accepted rollback boundary cannot fail. Physical cleanup and final record removal are idempotent, and a later failure does not reject the accepted deletion.

Explicit cleanup recovery can migrate missing/mismatched format-1 operation bindings only after exact-checkout validation and settlement; ordinary launches and unrelated format-2 mismatches remain strict. Repair replay recognizes only the current app's trusted bundled shader-tool relocation in preferences; captured request tools remain unchanged. Maintenance repair rejects pending Detach and conflicting proposals, and resumes matching saved intent without generating replacement IDs. Public-operation regressions exercise the reported stale-reconciliation concern; no speculative cancellation or paused-retry policy change was made.

Rollback retains hashes of all of a caller's proposed contents, so an earlier write remains recognizable after a later restoration write fails. Only metadata bytes stay cached after acceptance; payload screenshots and sources are released. Fault generations, including failed recovery writes, govern stale-completion filtering and the shared scheduling gate.

Progress snapshots supersede only covered files/revisions. Recovery-only barriers preserve pending journal progress. Immutable snapshots are coalesced before encoding on the serial writer, with unchanged-byte avoidance and existing capacity limits. Maintenance proposals are prepared outside the actor, cached by entry/configuration/binding generation, and revalidated by the repair action. Recovery status generation reads memory only. Release testing exposed an inherited-context assertion in the first wakeup implementation; the final wakeup uses an explicit actor hop and does not inherit a caller mutation token.

Regressions cover the six disposable review reproductions, errors before/after atomic replacement, failed/conflicting rollback, stale fault completion, restart without rollback bytes, rejected answers, durable repair preservation, accepted deletion interrupted during final metadata persistence, scheduling under overlapping commits, trusted relocation, legacy binding boundaries, repeated/conflicting maintenance repair, partial-file supersession, encoding work and responsive cached status under a held proposal read. Existing conservative ownership, interruption, paused-retry, retained-file and unlimited-implementation tests remain in the acceptance run.

The frozen-source Debug run passed **378 Swift core tests with six opt-in skips**, including local scene compilation/rendering/animation. Python **3.9.6 and 3.15.0 each passed all 119 worker tests**, with no failures or skips. The Python 3.15 log includes a subprocess `ResourceWarning`; its named process had exited when checked. No Python worker/checker source or lock changed in this follow-up.

The frozen-source Release run passed **178 service, persistence and packaged-resource tests with one opt-in skip**. The skipped Release case requires explicit credentials and a disposable checkout for real Codex publication. The Debug skips cover unrelated catalog performance probes, the worker profile (run in Release), live LAN/TLS and real Codex publication.

All **six isolated Mac UI tests passed**, including standalone Storage Recovery, guided configuration repair, retained-file Detach, Rebuild recovery and queued cancellation/deletion. Both Release app builds passed with signing disabled. Every packaged Python resource copy matches source, both apps contain no bytecode caches, and the packaged worker accepted the selected library's checker identity. The packaged checker compiled **68 authoring assets plus shader/snippet templates for macOS and tvOS**; Mac GPU verification passed **seven profile checks** on Apple M2 Pro. Runtime/UI/regression-source fingerprints matched before and after all eight native acceptance steps.

The Release idle-supervision profile measured **33.03 polls/s** and **0.4412% of one CPU core**. Slow-storage regressions query and stop the service while a writer is held, keep critical acknowledgements pending, and exercise status requests while a proposal read is held. These are bounded responsiveness checks, with structural encoding/write assertions rather than CI timing thresholds.

Persistence profiling loads both the service and writer from merged PR #36 (`aade843`) and uses the common native launch/settlement machinery. Five warm samples per child interpreter alternate baseline/current order on the same filesystem, with 200 stage events followed by clarification. Baseline encoding counts include payloads encoded before enqueue; current counts include surviving encodes after coalescing. The harness measures metadata replacements and their file/directory fsyncs independently. The earlier PR #35 commands describe that historical harness.

| Child interpreter | Fixture median, baseline → current | Service CPU median, baseline → current | Metadata encodings | Metadata replacements | Metadata fsyncs |
| --- | --- | --- | --- | --- | --- |
| Python 3.9.6 | 114.201 → 106.608 ms | 0.032599 → 0.027465 s | 618 → 18 | 4 → 4 | 8 → 8 |
| Python 3.15.0 | 55.510 → 47.268 ms | 0.028598 → 0.022703 s | 618 → 18 | 4 → 4 | 8 → 8 |

The fixture performs **97.1% fewer metadata encodes**, preserving the existing write/fsync reduction from PR #36. Results are local observations; structural regression tests enforce coalescing and unchanged-write behavior.

Final evidence is in `/tmp/holodeck-pr37-*`: `python39.log`, `python-current.log`, `native-{core,release,ui,mac-build,tv-build,package,metal,gpu}.log`, `native-{hashes,progress}.json`, and `profile{39,315}.json`. All eight final native steps passed with unchanged runtime/UI/regression-source hashes. Development runs, the executor-assertion run and the one-sample profile smoke test are excluded from final results.

Physical Apple TV and tvOS simulator runtime checks, live LAN/TLS and real Codex publication were not run. No live installation, request-enabling preference, checker artifact, library lock, Linux CI, merge or deployment changed. A later rollout must drain requests before replacing the matching native host and bundled worker.

Reproduction commands:

```sh
/usr/bin/python3 -B tools/test_shader_requests.py
python3 -B tools/test_shader_requests.py
HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore
HOLODECK_PROFILE_WORKER=1 swift test --package-path HolodeckCore -c release --filter 'ShaderRequestTests|ShaderLibraryToolTests|RequestPersistenceTests'
python3 -B tools/profile_request_persistence.py --baseline aade843 --samples 5 --stages 200 --python /usr/bin/python3
python3 -B tools/profile_request_persistence.py --baseline aade843 --samples 5 --stages 200 --python /opt/homebrew/bin/python3
```

## PR #37 follow-up: staged acceptance and storage recovery (2026-10-30)

This follow-up starts from `650cfa21799df56733c8df1b3b32f3fac38a3d91`, the merge of PR #37. Caller proposals are built from accepted state after acquiring the short metadata gate and registering with the writer. They publish only after durable acceptance. Preflight, reconciliation and catalog preparation/install keep the maintenance lease without holding that gate. Observer streams and polling share the same accepted records. Rejected proposals cannot restore earlier Detach, revocation, recovery or confirmed publication state. Canonical same-folder selection remains a no-op during maintenance.

Commit tickets remove cancelled waiters and reject cancelled preparation before the first filesystem replacement. Once replacement starts, cancellation cannot hide the actual commit/recovery result. Independent operation finalization completes even when its initiating task was cancelled. Dispatch stage and `active.json` share one staged batch; a rejected batch leaves the accepted request queued, preserves unresolved evidence and resumes through one scheduling wakeup after Storage Recovery.

The serial writer merges every fault's paths, accepted images and attempted hashes before releasing transaction evidence. Recovery convergence advances accepted images, and a later failure retains its own attempted bytes. Writer-issued fault/generation/attempt tokens prevent stale completion from clearing new faults. Recovery retries interrupted restoration and marker-removal syncs even when the desired bytes or absence are already visible. Restart recovery verifies accepted metadata before reloading it, retaining the trusted bundled-tool launch relocation without changing captured request tools. Rollback bytes remain in memory; no durable before-image store or general transaction log was added.

Encoding and essential-metadata capacity errors are typed validation failures before replacement. Normalized recovery stores return with a generation receipt and update actor state only when still current. Critical snapshots supersede only their covered progress after successful acceptance. Known metadata images avoid redundant reads; fingerprints are lazy, and payload before-images leave the cache after acceptance. Empty worker causes normalize to `nil`.

Regressions cover Detach rollback divergence, failed dispatch, queued and encoding-time cancellation, noncancellable replacement, observer leakage, same-folder selection, complete concurrent revocation, proposal freshness after writer registration, secondary rollback faults, repeated convergence faults, stale recovery tokens/callbacks, encoding-only failures, normalization races, capacity/Unicode bounds, external modifications, restart restoration, trusted tool relocation, partial-file supersession, cache retention and empty diagnostics. Two older cleanup tests now wait for durable recovery or the service's retirement predicate rather than assuming that an in-memory stage change completed disk persistence; both passed ten repeated runs. The restoration-sync regression was observed failing before its fix.

The frozen-source Debug run passed **403 Swift core tests with six opt-in skips**, including all **25 local scenes**. Python **3.9.6 and 3.15.0 each passed all 119 worker tests** with no skips. Both Python logs contain a subprocess `ResourceWarning`; both named PIDs had exited when checked. Debug skips cover three unrelated catalog performance probes, the worker profile (run in Release), live LAN/TLS and real Codex publication.

Both Release apps built successfully with signing disabled. Both Mac copies and the tvOS copy of each packaged Python/checker resource matched source; neither app contained `.pyc` files. Native `artifact-info` and the packaged worker accepted the unchanged library checker lock. The packaged checker compiled **68 authoring assets plus shader/snippet templates for macOS and tvOS**, and Mac GPU verification passed **seven profiles**, including the 196,000-case seed oracle on Apple M2 Pro.

Local validation used macOS 27.0.1 and Xcode 27.2 (27B52). This installation required an explicit SDK libc++ include path for SwiftPM/app compilation. Xcode's default Metal resolver reported a missing matching component. A temporary `/tmp/pr38-metal-tools/xcrun` shim used the already-mounted Metal 27.1 toolchain (`metalfe-32023.921.6`) with the Xcode 27.2 SDKROOT. Separate IR probes confirmed `air64` macOS and tvOS 27.2 targets. No system toolchain, checker bytes or library configuration changed.

All **six selected isolated Mac UI tests passed together**, with no failures or skips: queued cancellation/retained records, Detach evidence, reconciliation retry, publication recovery, guided configuration repair and standalone Storage Recovery. The user dismissed the unrelated Comet permission dialog before the final checks. The resumed run exposed a malformed hand-written guided-repair fixture: Foundation preserved `/var` while real operation targets use `realpath`'s `/private/var`. The fixture now writes the verified canonical target and includes journal diagnostics on failure; production ownership checks are unchanged. Earlier diagnostics also exposed the trusted-tool reload issue, covered by the passing restart regression. Runtime/core-regression sources stayed unchanged from the 403/203-test acceptance runs, and the corrected UI-source fingerprints matched before and after the final six-test run. Physical Apple TV, tvOS simulator runtime, live LAN/TLS and real Codex publication checks were not run.

The final frozen-source Release run passed **203 service, persistence and packaged-resource tests with one opt-in skip** (real Codex publication). The idle-supervision profile measured **31.41 polls/s** and **0.4694% of one CPU core**. Runtime/regression-source hashes matched before and after the final Debug/Release runs and all three persistence profiles.

Release persistence profiling compares both actor and writer from merged PR #37 with this tree on the same filesystem. Five samples alternate baseline/current order, using 200 stage events followed by clarification. The slow-storage fixture injects five milliseconds before every replacement on both sides. The harness counts metadata encodes separately from newly staged payloads. Metadata replacements account for file and parent-directory fsyncs; operation/process evidence is excluded equally.

| Child interpreter / storage | Fixture median, baseline → current | Service CPU median, baseline → current | Maximum sampled actor reply, baseline → current |
| --- | --- | --- | --- |
| Python 3.9.6 / normal | 137.000 → 163.904 ms | 0.039965 → 0.040350 s | 0.537 → 0.306 ms |
| Python 3.15.0 / normal | 59.128 → 57.743 ms | 0.031041 → 0.030187 s | 0.100 → 0.140 ms |
| Python 3.9.6 / 5 ms replacement delay | 244.459 → 305.629 ms | 0.046906 → 0.049636 s | 0.159 → 0.625 ms |

All three fixtures retain **18 metadata encodes, four metadata replacements and eight metadata fsyncs**. Persistence byte reads are **0 → 0** in these warm metadata fixtures; dedicated regressions verify that repeated preferences writes reuse known images and that payload bytes are released. Persistence hash calls are **2 → 4**, reflecting staged dispatch/payload rollback evidence. The Python 3.9 fixture is slower; the evidence does not establish a general latency improvement. These measurements have no CI timing threshold. Structural assertions cover coalescing, unchanged writes, cached reads, cancellation and slow-writer responsiveness.

Final logs are `/tmp/pr38-{python39,python-current,core-final,release-final,mac-build-final,tv-build-final,package-final,metal-final,gpu-final}.log`. Fingerprints/progress are `/tmp/pr38-{frozen-hashes,native-progress,profile-progress}.json`; benchmark samples are `/tmp/pr38-{profile39,profile315,profile-slow}.json`. Final UI evidence is `/tmp/pr38-ui-complete.log`, with `ui-complete-state.json` and `ui-complete-hashes.json` under the same `/tmp/pr38-` prefix. Earlier UI attempts and fixture diagnostics remain in `/tmp/pr38-ui-{final,diagnosis,unblocked,guided-diagnostic,guided-fixed}.log`. Superseded development failures, the pre-fix restoration regression and the profile smoke run are excluded from passing acceptance totals.

Linux CI, checker artifacts, library locks and the live installation/request settings are unchanged. No merge or deployment occurred. A later rollout must drain requests before replacing the matching native host and bundled worker.

Reproduction commands (the explicit libc++ include is local to this Xcode installation):

```sh
/usr/bin/python3 -B tools/test_shader_requests.py
/opt/homebrew/bin/python3 -B tools/test_shader_requests.py
HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore -Xcxx -isystem -Xcxx /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.2.sdk/usr/include/c++/v1
HOLODECK_PROFILE_WORKER=1 swift test --package-path HolodeckCore -c release --filter 'ShaderRequestTests|ShaderLibraryToolTests|RequestPersistenceTests' -Xcxx -isystem -Xcxx /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.2.sdk/usr/include/c++/v1
/usr/bin/python3 -B tools/profile_request_persistence.py --baseline 650cfa2 --samples 5 --stages 200 --python /usr/bin/python3
/usr/bin/python3 -B tools/profile_request_persistence.py --baseline 650cfa2 --samples 5 --stages 200 --python /opt/homebrew/bin/python3
/usr/bin/python3 -B tools/profile_request_persistence.py --baseline 650cfa2 --samples 5 --stages 200 --python /usr/bin/python3 --slow-ms 5
```


## PR #38 follow-up — ordered acceptance and recovery authorization (2026-10-30)

Metadata snapshots enter the serial writer synchronously before callers await their receipts. Tentative revisions cannot supersede accepted progress; progress also waits while a newer caller proposal is awaiting acceptance. Accept and reject resolve that barrier without dropping independent recovery intent. Record changes arriving during a caller commit are replayed as transitions against the accepted result. Terminal cancellation and deletion guards prevent revival; the original public-path resurrection allegation remains unproven, and the gated deletion regression establishes the invariant without claiming a reproduction.

Reload remains cancellable during preparation and completes acceptance once installation starts. Detach drains that boundary before finalization. Preferences-write failure retains the confirmed catalog, prior accepted configuration and storage blocker. Recovery authorization belongs to a matching writer token; decoding, validation and cancellation failures close it. Blocked writes add no candidate hashes or summary writes. Recovery removal supports the same root aliases as writes, and a no-fault completion removes nothing.

Background encoding/capacity failures expose explicit Storage Recovery while preserving the last durable metadata and pending facts. Caller-only validation rejects the proposal without inventing an I/O fault. A successful convergence receipt supplies the validation callback floor. Startup and accepted-state reload share normalization, including detached disabling. Optional dispatch metadata distinguishes prepared work and verified retirement. Unlaunched faults remain eligible without checkout-recovery entries; interrupted implementation resumes as repairing with exact patch bytes retained. Retirement is resumable across storage blockers and restart. Manual Recovery invalidates and drains the old observer before storage restoration can suspend; the observer-drain regression passed ten consecutive isolated runs before the final suites.

No-op delivery, duplicate UUID submissions and accepted performance duplicates with new UUIDs bypass metadata admission. A held unrelated commit does not delay them. Ten delivery polls plus ten duplicate submissions perform zero metadata encodes, reads, hashes or replacements in the structural regression. New submissions still wait for durable acceptance. Empty worker failure details do not add an empty original-error label.

Final validation used macOS 27.0.1, Xcode 27.2 (27B52), Swift 6.4.2, Python 3.9.6 and Python 3.15.0:

- Python worker coverage: **119 tests passed on each interpreter**.
- Full core/native coverage: **423 tests, 6 opt-in skips, zero failures**, including local scene and GPU regressions.
- Release worker/core/packaging coverage with supervision profiling enabled: **223 tests, 1 opt-in skip, zero failures**.
- Isolated Mac UI coverage: **6 tests, 0 skips, zero failures**; queued cancellation/retention, Detach, reconciliation, guided repair, Storage Recovery and publication recovery.
- Both unsigned Release app builds passed. Existing `/tmp/HolodeckPR38Validation` derived data was rebuilt from this tree; it is a build cache, not the live installation.
- Packaged resource checks passed for both apps, with exact source checksums and no packaged bytecode caches. The packaged native identity matched its bundled lock and the selected library; the packaged worker accepted that identity.
- The packaged checker compiled **68 assets plus shader/snippet templates for macOS and tvOS**. Mac GPU verification passed **seven profile checks** on Apple M2 Pro.

The local Metal resolver still lacks its matching component. The temporary `/tmp/pr38-metal-tools/xcrun` wrapper reused the already-mounted Metal 27.1 component with each Xcode 27.2 SDKROOT, as in the previous validation; no compiler installation or checker bytes changed. Physical Apple TV, tvOS simulator runtime, live LAN/TLS and real Codex publication checks were not run.

Release profiling compares the actor and writer from merged PR #38 (`104ad2e`) on the same filesystem, alternating baseline/current order for five samples per fixture, with 200 stage events followed by clarification. Wall and CPU columns are medians; reply latency is the maximum observed per fixture. Count ranges retain sample variation. Metadata fsync accounting includes each file and parent-directory sync and excludes operation/process evidence equally. The Release supervision fixture measured 29.86 polls/s and 0.396% CPU. These local measurements do not impose CI timing thresholds.

| Fixture | Wall ms, baseline → current | CPU ms | Metadata encodes | Replacements | Fsyncs | Byte reads | Hashes | Peak actor reply ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Python 3.9 | 111.63 → 110.74 | 31.65 → 31.52 | 18 → 24 | 4 → 6 | 8 → 12 | 0 → 0 | 4 → 8 | 0.21 → 0.07 |
| Python 3.15 | 52.09 → 53.02 | 24.98 → 25.34 | 18 → 24 | 4 → 6 | 8 → 12 | 0 → 0 | 4 → 8 | 0.07 → 0.06 |
| Python 3.9, 5 ms storage delay | 221.02 → 260.17 | 36.08 → 37.13 | 18 → 21–24 | 4 → 5–6 | 8 → 10–12 | 0 → 0 | 4 → 7–8 | 0.09 → 0.15 |

Additional per-job metadata records the dispatch binding and verified retirement; the table reports its cost alongside the no-op and coalescing improvements. Structural tests enforce unchanged-write avoidance, held-commit responsiveness, payload release, progress barriers and recovery provenance.

Final evidence is `/tmp/pr39-{python39,python-current,core-final,release-final,mac-build,tv-build,package,metal,gpu,ui,profile39,profile315,profile-slow}.log`, `/tmp/pr39-native-progress.json`, `/tmp/pr39-frozen-hashes.json` and `/tmp/pr39-ui.xcresult`. Runtime, UI, regression and profiling source hashes matched before and after all eleven native steps. Earlier development failures and interrupted acceptance attempts are excluded from these totals; `/tmp/pr39-core-observer-race.log` retains the observer-race reproduction, and `/tmp/pr39-drain-stress.log` records the isolated repetitions.

Linux CI, checker artifacts, library locks, network contracts and the live installation/request settings are unchanged. No merge or deployment occurred.


## Request transition and startup recovery follow-up — 2026-11-05

Settlement proof now belongs to the current worker attempt. Starting another attempt invalidates the previous proof, and a failed settlement cannot retire its active marker. Metadata-blocked cleanup retains its pending intent without acquiring an ordinary cleanup failure. Every marker-retirement failure retains evidence and exposes the corresponding journal recovery action.

Deferred record facts are typed commands applied against accepted state. Status, cleanup intent, recovery priority and retirement decisions are made together when each command is applied; callers that depend on the resulting record await its receipt. Stopping and process observation remain immediate. Writer validation errors carry the actual failed snapshot's revision, operation and paths through progress coalescing and delayed callbacks. A successful recovery floor therefore excludes old callbacks without inventing a new revision for them.

Startup metadata inspection and journal retirement share one in-flight load. Cancelling a waiter does not cancel the shared inspection. First initialization reuses its parsed preferences; subsequent initialization and trusted bundled-tool relocation remain supported. The recognized legacy preferences missing shader-tool/reasoning additions receive their original defaults. Invalid required fields, root markers and recovery stores instead produce a file-specific Storage Recovery row while cached serving continues. Original files, including dangling links, are retained until explicit repair and Retry Recovery. Parked activation/clarification requests remain parked, and terminal cleanup retains recovery priority. Unmatched raw process evidence remains conservative. The legacy process-ownership behavior is unchanged.

Candidate fingerprints are lazy on successful ordinary writes. Attempted bytes are retained until the outcome is known; transactions and uncertain replacements still retain the fingerprints required for rollback and recovery ownership. The four-write structural regression performs zero unused candidate hashes, while the request profile halves hashes from eight to four. Existing unchanged-write, payload-release, rollback and capacity regressions remain passing.

Final validation used macOS 27.0.1, Xcode 27.2 (27B52), Swift 6.4.2, Python 3.9.6 and Python 3.15.0:

- Python worker coverage: **119 tests passed on each interpreter**.
- Full core/native coverage: **438 tests, six opt-in skips, zero failures**, including all **25 indexed local scenes** and the enabled GPU checks.
- Release request/persistence/packaging coverage: **238 tests, one opt-in skip, zero failures**. The supervision fixture measured **33.77 polls/s and 0.57% CPU**.
- Thirteen gated dispatch, retry, retirement, record-transition and startup regressions passed ten optimized repetitions: **130 test executions**.
- Final-source isolated Mac UI coverage: **seven tests, zero failures**, including corrupt startup preferences with cached serving, explicit Storage Recovery, maintenance repair, queued cancellation, reconciliation and Detach.
- Both unsigned Release app builds passed. Packaged worker/process modules and checker artifacts exactly matched source bytes, no bytecode caches were packaged, and native artifact identity matched both the bundled and selected-library locks.
- The packaged checker compiled **68 assets plus shader/snippet templates for macOS and tvOS** using the available matching Metal component. Mac GPU verification passed **seven profile checks** on Apple M2 Pro.

Release persistence profiling compares against the already committed local fixes at `e5cf5ca` (the identical tree is published here as prerequisite commit `5bb1d3c`), on the same filesystem, alternating baseline/current order for five samples per fixture. Each fixture emits 200 stage events and clarification. Wall and service-process CPU values are medians; reply latency is the maximum observed. Count ranges retain sample variation. Fsync accounting includes metadata file and parent-directory synchronization and excludes operation/process evidence equally.

| Fixture | Wall ms, baseline → current | CPU ms | Metadata encodes | Replacements | Fsyncs | Byte reads | Hashes | Peak actor reply ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Python 3.9 | 105.24 → 108.02 | 29.57 → 30.43 | 24 → 24 | 6 → 6 | 12 → 12 | 0 → 0 | 8 → 4 | 0.20 → 0.19 |
| Python 3.15 | 46.61 → 46.49 | 23.64 → 23.70 | 24 → 21–24 | 6 → 5–6 | 12 → 10–12 | 0 → 0 | 8 → 4 | 0.05 → 0.08 |
| Python 3.9, 5 ms storage delay | 319.76 → 335.71 | 40.18 → 52.27 | 24 → 24 | 6 → 6 | 12 → 12 | 0 → 0 | 8 → 4 | 0.14 → 0.05 |

These samples establish the hash-work reduction and retained responsiveness; they do not establish a wall-time improvement. Structural assertions enforce the intended work bounds without CI timing thresholds.

Evidence is `/tmp/recovery-{python39,python315,core-accepted,release,writer-final,writer-release-final,stress,ui-final,mac-build,tv-build,package,metal,gpu}.log`, `/tmp/recovery-ui-final.xcresult`, `/tmp/recovery-native-progress.json`, and `/tmp/recovery-profile{39,315,-slow}.json`. Frozen runtime and regression hashes matched throughout final full-core, UI, app/package/native verification and profiling. Earlier development fixture failures are excluded from these acceptance totals.

The six full-core opt-in skips cover three unrelated catalog profiles, live LAN/TLS, real Codex publication and the supervision profile run separately in Release. Physical Apple TV and tvOS simulator execution were not run. Linux CI, checker bytes/locks, network contracts, root-alias support, termination budgets and template editing scope are unchanged. No live installation replacement, enabling of requests, merge or deployment occurred.

## PR #40 follow-up — metadata admission and durable revocation (2026-11-06)

Completing startup inspection no longer authorizes writes. The service and serial writer require an accepted metadata baseline and completed storage-fault inspection. Revisioned permits travel with progress snapshots, direct writes and journal operations; readiness invalidation is ordered atomically against entry into a commit. Queued work can be rejected before mutation, while a started commit finishes its actual outcome. Archival and deletion use the same admission boundary. Failed startup followed by Verify, selection, submission, revocation or Detach preserves the exact retained journal, recovery and detach-acknowledgment bytes. Repairing directory access rechecks previously uninspected storage-fault evidence without replacing newer in-memory rollback state. Process-retirement errors retain their journal category instead of becoming root metadata-read errors.

Initialization retains its first supplied settings until authoritative preferences can be decoded. Current accepted selection supersedes historical load snapshots. If explicit startup recovery finds no saved preferences, it persists the supplied settings with requests disabled until Verify succeeds; valid saved preferences take precedence. An isolated live preferences repair validates against accepted settings and preserves request state, ordinary cleanup failures and the accepted enabled flag. Full reconstruction is confined to startup or storage recovery that requires it, preserving independent facts received during inspection. Configuration decoding is strict for captured requests, recovery entries and worker bindings; only preferences and their UserDefaults fallback recognize missing shader-tool and reasoning fields. The Mac observes a revisioned setup snapshot and never saves blocked initialization defaults or editable draft fields as accepted settings.

Trusted TV approvals now use a versioned envelope that also reads the old approval array. Each revocation records its operation UUID and device ID atomically with approval removal. Pending intents coalesce by device and have a 64 KiB encoded bound. Keychain or capacity failures preserve approval state. Successful trusted commits close authenticated sessions and stop matching owned work, even if request metadata cannot be read. The coordinator registers before scheduling, replays request cancellation durably, and acknowledges the exact trusted intent before allowing new submissions or checkout dispatch. Restart, reapproval, replay and acknowledgment failures retain the intent and expose Retry Recovery. Record-independent lifecycle completion schedules retirement and wakeups for missing/deletion-pending records without resurrecting them or retiring a newer execution. The originally reported public queue-stall scenario remains unproven; regression coverage establishes these lifecycle invariants.

Progress diagnostics retain request, stage, logical operation and actual snapshot revision through coalescing. New validation callbacks require their recorded origin; older markers remain readable without producing invented revisions. Immediate record transitions return their result directly, and only queued callers awaiting application allocate a ticket. Transaction and recovery bookkeeping share candidate images. Structural tests require zero unused ordinary-write hashes, one candidate hash for the recovery replacement previously hashed twice, and no tickets for immediate transitions. Empty diagnostic causes do not produce dangling original-error labels.

Validation used macOS 27.0.1, Xcode 27.2 (27B52), Swift 6.4.2, Python 3.9.6 and Python 3.15.0:

- Python worker coverage: **119 tests passed on each interpreter**; no worker/checker artifact changes.
- Final full core/native coverage: **456 tests, six opt-in skips, zero failures**, including all **25 indexed local scenes** and enabled GPU checks.
- Release request, persistence and packaged-resource coverage: **256 tests, one opt-in skip, zero failures**. The supervision fixture measured **29.95 polls/s and 0.57% CPU**.
- Thirteen gated regressions passed ten optimized repetitions: **130 test executions**. A retirement test/profiling-fixture race was corrected by waiting for durable dispatch removal before externally replacing metadata or removing fixture directories; that case and the admission/origin regressions then passed twenty additional optimized repetitions (**60 executions**, **190 total**).
- An earlier isolated Mac UI run passed **seven tests**. The final expanded preferences/UserDefaults restoration UI case is **blocked from execution at the user's request because desktop windows interfere with the test app**; the final isolated UI test bundle passed `build-for-testing` without execution. These are not claimed as final-source UI runtime passes.
- Both unsigned Release app builds passed. Packaged worker modules and checker bytes exactly match source; artifact identity matches the bundled and selected-library locks, and no bytecode cache is packaged.
- The packaged checker compiled **68 assets plus shader/snippet templates for macOS and tvOS**. Mac GPU verification passed **seven profile checks** on Apple M2 Pro.

Release profiling compares against merged PR #40 at `4d7423359e6089096284f351c5478b5da178980c`, on the same filesystem and interpreter. Five samples alternate baseline/current order, each emitting 200 stage events and clarification and waiting for durable retirement. CPU and wall values are medians; reply latency is the maximum observed. Counts instrument writer work and record-transition tickets, rather than total application allocations. Each metadata replacement accounts for file and parent-directory fsync; operation/process evidence is excluded equally.

| Fixture | Wall ms, baseline → current | CPU ms | Record tickets | Metadata encodes | Replacements / fsyncs | Writer byte reads / hashes | Peak actor reply ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Python 3.9 | 118.17 → 117.91 | 34.98 → 34.58 | 206 → 0 | 24 → 24 | 6 / 12 → 6 / 12 | 0 / 4 → 0 / 4 | 0.25 → 0.35 |
| Python 3.15 | 63.56 → 88.25 | 33.11 → 35.63 | 206 → 0 | 24 → 24 | 6 / 12 → 6 / 12 | 0 / 4 → 0 / 4 | 0.99 → 0.16 |
| Python 3.9, 5 ms storage delay | 266.76 → 276.79 | 43.23 → 42.48 | 206 → 0 | 24 → 24 | 6 / 12 → 6 / 12 | 0 / 4 → 0 / 4 | 0.21 → 0.43 |

These measurements establish the ticket-allocation reduction and retained responsiveness, with unchanged ordinary write/encoding/hash counts. They do not establish a wall-time improvement. CI uses structural work assertions rather than timing thresholds.

Evidence is `/tmp/metadata-{python39,python315,core-verified,release,stress,retirement-release,retirement-stress,ui-final,ui-build-only,mac-build,tv-build,package,metal,gpu}.log`, `/tmp/metadata-ui-final.xcresult`, `/tmp/metadata-native-progress.json`, and `/tmp/metadata-profile{39,315,-slow}.json`. Earlier development failures and the earlier UI runtime run are excluded from final-source runtime totals.

The six full-core opt-in skips cover three unrelated catalog profiles, live LAN/TLS, real Codex publication and the supervision profile run separately in Release. Physical Apple TV and tvOS simulator execution were not run. Linux CI, checker artifacts/locks, network contracts, root aliases, termination budgets and the template-edit prohibition remain unchanged. No live installation replacement, enabling of live requests, merge or deployment occurred.

## PR #41 follow-up — ordered TV revocation and recovery boundaries (2026-11-06)

Trusted approval, revocation and acknowledgment changes now share one cancellable mutation lease. Candidates remain current through reservation and the atomic trusted write; duplicate revokes reuse the pending device intent. Committed revocation invalidates the old authentication lifetime and reaches the request service before lease handoff. Replay runs independently of callers, drains newly added intents and returns each caller its own result. An unrelated failed intent does not turn a successful revoke into a replay-busy error. Coordinator identity and revision protect snapshots and acknowledgments; an exact durable intent remains eligible for replay after another device advances the trusted revision. Unpublished reservations can be retired, while missing durable intent remains recovery evidence.

Request revocation waits for preceding submission acceptance before scanning records and retains its independent cancellation fact across storage failure. Queued calls retain their original authorization lifetime through actor hops, so acknowledgment cannot make an old call valid again. Active call scopes and connection authorizations are retired rather than accumulating device history. Known intents fence their devices without stopping unrelated jobs. Unknown approval storage blocks TV admission/dispatch, while safe Mac preparation remains available. Unrelated TVs can queue during healthy revoked cleanup, but checkout reuse still waits for settlement and cleanup; failed cleanup and ownership uncertainty retain their blockers.

Ordinary metadata readiness and recovery-token lifetime are independent: healthy no-op recovery preserves ordinary permits, and expired recovery permits cannot write even when ordinary readiness is healthy. Failed folder selection cannot save substitute settings during blocked initialization. Accepted setup updates preserve editable drafts and back up only accepted values. Initialization and recovery share preferences validation, and successful recovery refreshes TV guidance. The existing journal-specific startup-retirement recovery remains covered; the reported ordinary-retirement failure was not reproduced. An injected otherwise-unclassified post-load failure now produces an operational recovery row with its original diagnostic.

The Mac observes one immutable local state containing jobs, recovery, cleanup eligibility and accepted setup, replacing four follow-up actor queries per jobs update. Unchanged setup produces no backup write. Synchronous preparation reuses its admission permit, while writer-side mutation checks remain. Trusted decoding validates the pending-intent bound without re-encoding the entire envelope; successful revoke/acknowledgment produces two validated candidates, and already-unapproved no-ops produce none. The profiling tool defaults to merged PR #41 and reads its native ticket statistics.

Final-source validation on macOS 27.0.1, Xcode 27.2 / Swift 6.4.2 and Apple M2 Pro:

- **119 Python worker tests passed on Python 3.9.6**, and **119 passed on Python 3.15.0**. Worker sources and checker artifacts are unchanged.
- **478 Swift/core/native tests completed**, with six opt-in skips and no failures; the authoring fixture verified **25 indexed local scenes**.
- **278 selected Release tests completed**, with one opt-in skip and no failures. Supervision measured **30.31 polls/s and 0.32% idle CPU**.
- Eighteen gated approval, replay, acceptance, cleanup, storage-authority and TLS regressions passed ten optimized repetitions: **180 test executions**.
- Three headless checks of the actual Mac model, using only a redirected temporary request directory and in-memory defaults, passed: exact backup retention after blocked selection; preserved editable model alongside accepted-folder backup; and no unchanged backup writes across repeated local updates.
- The expanded isolated Mac UI regression bundle passed **`build-for-testing`**. UI runtime checks remain **blocked at the user's request because desktop windows interfere with the fixture app**; no final-source UI runtime pass is claimed.
- Both unsigned Release apps built. Packaged worker/process/checker resources match source bytes, native identity matches the bundled and selected-library locks, and no bytecode cache is packaged.
- The packaged checker compiled **68 assets plus shader/snippet templates for macOS and tvOS**. Mac GPU verification passed **seven profiles**.

Release persistence profiling compares against merged PR #41 at `5f44344791ae6044d94538bf8f631d6a2d30051d` on the same filesystem and interpreter. Five samples alternate baseline/current order, each emitting 200 stages and clarification and waiting for durable retirement. Wall/CPU values are medians and reply latency is the maximum observed. Counts cover metadata replacements and their file/parent-directory fsyncs, excluding operation/process evidence equally; ticket counts are record-transition tickets, not total allocations.

| Fixture | Wall ms, baseline → current | CPU ms | Metadata encodes | Replacements / fsyncs | Writer byte reads / hashes | Record tickets | Peak actor reply ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Python 3.9 | 114.16 → 112.11 | 35.03 → 35.44 | 24 → 24 | 6 / 12 → 6 / 12 | 0 / 4 → 0 / 4 | 0 → 0 | 0.13 → 0.08 |
| Python 3.15 | 57.69 → 57.35 | 29.42 → 28.53 | 24 → 24 | 6 / 12 → 6 / 12 | 0 / 4 → 0 / 4 | 0 → 0 | 0.09 → 0.24 |
| Python 3.9, 5 ms storage delay | 276.14 → 320.85 | 36.41 → 40.07 | 24 → 24 | 6 / 12 → 6 / 12 | 0 / 4 → 0 / 4 | 0 → 0 | 0.06 → 0.18 |

The delayed-storage fixture is slower in these samples. These measurements establish retained actor responsiveness and unchanged ordinary serialization/write/hash work, not a wall-time improvement. Tests enforce structural work bounds without CI timing thresholds.

Evidence is `/tmp/revocation-{python39,python315,core-verified,release,races,model,ui-build,mac-build,tv-build,package,metal,gpu}.log`, `/tmp/revocation-ui-build.xcresult`, `/tmp/revocation-native-progress.json`, and `/tmp/revocation-profile{39,315,-slow}.json`. Frozen runtime hashes matched final core, app/native verification, Release repetitions and profiles. Earlier development failures are excluded from acceptance totals.

The six full-core skips cover three unrelated catalog profiles, live LAN/TLS, real Codex publication and supervision profiling performed separately in Release. A tvOS 27 simulator is available, but simulator execution was not run; no physical Apple TV was connected. Linux CI, checker artifacts/locks, network messages, journal formats, root aliases, supervision/retry rules, termination budgets and template-edit restrictions remain unchanged. No live installation replacement, enabling of live requests, merge or deployment occurred.


## PR #42 review follow-up — revocation completion and coordinator handoff (2026-11-06)

Exact revocation acknowledgment now owns the trusted-removal completion boundary. It validates the current coordinator and durable intent before invoking the storage write, retains the device fence until that write succeeds, and retires the intent before releasing a waiting coordinator registration. Trusted I/O runs outside the request actor. The server publishes its remaining-intent list and sequence only after successful completion. A write failure leaves the persisted intent and device fence intact.

A replacement arriving before completion admission prevents the old owner from removing trusted evidence; the new owner replays the unchanged intent. A replacement arriving during completion waits for its actual outcome before inspecting the trusted snapshot. This closes the lost-acknowledgment interval without clearing unresolved durable IDs or introducing persisted tombstones. Other pending device intents survive handoff, and missing durable evidence still requires recovery.

Three new gated regressions cover replacement after request cancellation has begun, handoff during slow trusted removal, and failed trusted removal followed by retry. They assert exact retained trusted bytes, preserved reapproval tokens, device fencing, unrelated request acceptance during slow I/O, cancellation after the write starts, preservation of another pending intent, and successful Retry Recovery.

Validation:

- Full Swift core and packaged-resource suite: **481 tests, six skips, zero failures**, with the authoring/GPU fixture enabled.
- Final focused Debug and Release selections: **nine tests passed in each configuration**, including TLS reapproval and the strengthened distinct-request fence assertion.
- Final optimized handoff/revocation/TLS selection: **20 repetitions, 180 test executions, zero failures**.
- Unsigned Mac Release app: **build succeeded**.
- Structural checks retain two trusted candidate encodings per completed revoke/removal and no extra trusted write for completion or handoff.

Evidence: `/tmp/pr42-handoff-core.log`, `/tmp/pr42-handoff-final-{debug,release,races}.log`, and `/tmp/pr42-handoff-mac-build.log`. The Python worker, checker and shaders were unchanged and their separate suites were not rerun for this Mac coordination fix. Desktop UI runtime checks remain blocked under the existing user instruction; no UI runtime result is claimed.


## PR #43 follow-up — shared trusted authority and server replacement (2026-11-07)

Production catalog servers now share one in-process authority for the TV-approval Keychain account. It owns the accepted envelope, trusted revisions, mutation admission, registration generations, replay and bounded diagnostics. Test servers that share a backend explicitly share the same authority. Server-local approval snapshots serve authentication and display; they cannot independently authorize a trusted write or replay.

Approval, revocation and exact-intent removal retain the authority's mutation lane through reservation, trusted persistence and service notification. Provisional cancellation leaves accepted approvals unchanged; a started write finishes its actual outcome. The request service retains the authority's stable identity across transport replacements, so a late server callback cannot erase a durable intent or hide its original EIO. Initiating and secondary intent diagnostics remain separate and bounded. Candidate preparation and accepted-write publication are shared; rejected stale owners encode nothing, handoffs write nothing, and a completed revoke/removal still uses two envelope candidates and two successful trusted writes.

Registrations receive generations when admitted. A queued replacement waits while the accepted binding remains usable. Preparation reloads trusted storage under authority ownership, then rechecks cancellation and generation. Only the newest eligible admission activates; cancelling it does not revive an older superseded registration. Once acceptance begins it completes before another replacement. Prior permits are invalidated and the old listener/sessions retire through normal teardown without revoking approvals or cancelling accepted jobs. A retired server cannot reclaim ownership through `start()`; explicit registration is required. Failed preparation leaves the prior binding intact.

Deterministic regressions witness queued and preparing registration generations before releasing storage gates. They cover reserved revocation, failed removal, stale preloaded snapshots, opposing task priorities, multiple replacements, cancellation, repeated registration, old-owner write rejection and initial inspection recovery. Real isolated TLS pairing/reapproval proves that replacement preserves the newer token and accepted queued work, rejects the old token, retires old transport/authorization permits, and successfully reauthenticates through the replacement.

Final-source validation on macOS 27.0.1, Xcode 27.2 / Swift 6.4.2:

- Full Swift core/native and packaged-resource suite: **489 tests, six opt-in skips, zero failures**, with the local authoring/GPU fixture enabled; **25 local scenes** verified.
- Focused Debug and Release selections: **61 tests, two opt-in skips, zero failures in each configuration**.
- Twenty optimized repetitions of 20 gated mutation, handoff, replay and isolated TLS cases: **400 test executions, zero failures**.
- Both unsigned Release app builds succeeded. No installation, live request enabling, merge or deployment occurred.
- Structural assertions cover zero stale-owner candidate encodings, no handoff writes, preserved normal successful-write counts and no encoding/writes for no-op revokes. Registration state is bounded to the active preparation, newest pending ticket and one failed preparation; intent diagnostics are bounded and retired with their exact intent.

An earlier full run timed out in the existing manual-supervision-retry fixture and hit an assertion in the existing suspended-teardown fixture. Both passed the final full run and focused selections, then **ten isolated Debug repetitions (20 executions)** without a worker-runtime change. Those earlier failures are excluded from the acceptance totals above.

Evidence: `/tmp/trusted-core-verified.log`, `/tmp/trusted-debug-verified.log`, `/tmp/trusted-final-release.log`, `/tmp/trusted-final-races.log`, `/tmp/trusted-worker-isolation.log`, `/tmp/trusted-final-counts-{debug,release}.log`, `/tmp/trusted-mac-verified.log`, `/tmp/trusted-final-tv-build.log`, and `/tmp/trusted-final-source.json`. Frozen runtime and regression hashes matched the final verification. The six full-suite skips cover three unrelated catalog profiles, live Bonjour/LAN discovery, real Codex publication and supervision profiling. Isolated loopback TLS tests did run.

Desktop UI runtime checks remain **blocked at the user's instruction**. Physical Apple TV and tvOS simulator execution were not run. Worker/checker/shader sources, checker artifacts and locks are unchanged; their separate Python, compile-all-Metal and GPU-profile suites were not rerun for this trusted-state coordination change. Linux CI, network messages and journal/envelope formats are unchanged. Coordination is within one app process; it adds neither interprocess locking nor a persisted handoff log.


## PR #44 follow-up — replay receipts and server lifecycles (2026-11-07)

Trusted revocation replay now records a durable cancellation receipt for each request-service runtime and registration epoch. Removal waits for every required target, including a prior service with unresolved cancellation or storage recovery. A transport replacement using the same service reuses successful applications; a failed application or trusted removal is retried through explicit recovery. A committed removal whose fence finalization was rejected retains its receipt and evidence, so recovery can finish without another trusted write. Late completion cannot clear a different authority's fence.

Credential validity, binding generation and continuing server lifetime are separate. Rebinding, retirement and interrupted post-read/post-control replies close transport transiently; permanent `revoked` replies require rejected credentials. Failed/cancelled initial registration and vacancy rejection can be retried, while retired lifetimes cannot upgrade queued mutations after reactivation. Final teardown invalidates pending registration and listener starts. Ordinary stop/sleep keeps the accepted registration.

Pairing eligibility is checked at trusted write admission, ordered against final retirement. Closure, expiry or decline before admission prevents the write. Once admitted, persistence finishes its actual outcome. If issuance then becomes impossible, the approval stays saved and the local caller receives an explicit re-pairing error. Actual TLS client coverage verifies that saved tokens survive replacement, then fail permanently after genuine revocation.

All actual Keychain approval accounts share authorities keyed by service/account; custom backends still explicitly inject a shared authority. Long-lived metadata uses weak request-service handles. Local server/model leases pause new dispatch after the last owner disappears, without interrupting admitted execution, publication or settlement. Queued/waiting records stay durable. Retirement tasks and versioned recovery pins retain services while ownership or writer before-images remain unresolved, then release healthy idle services. The account registry prunes weak idle entries. Trusted diagnostics are separate from serving status, and clearing a failure restores the current transport message. Bounded diagnostic composition and cancellable ticket awaiting are shared.

Final-source validation on macOS 27.0.1, Xcode 27.2 / Swift 6.4.2:

- Full Swift core/native and packaged-resource suite: **515 tests, 6 opt-in skips, zero failures**, with `HOLODECK_AUTHORING_FIXTURE` and the core GPU fixture enabled.
- Final focused Release lifecycle, persistence and publication selection: **73 tests, zero failures**. Final focused Debug boundaries also passed.
- **20 optimized repetitions, 640 test executions, zero failures**, covering all authority/lifecycle cases plus ownerless publication boundaries. Every subprocess had a deadline.
- Both unsigned Release app builds succeeded. The bundled native tool's artifact identity and resource integrity were checked locally.
- Structural assertions cover no encoding/writes for ineligible pairing or stale owners, no-op revokes, exact trusted bytes, two writes per completed revoke/removal, retry admission, account sharing, bounded weak registry entries and recovery-pin release. Gated writes witness unrelated queries and accepted-owner state before their gates are released; there are no CI timing thresholds.

The same 200-revocation profile ran against merged PR #44 (`0e77898`) and this change, using the same Swift interpreter/compiler, injected trusted backend and filesystem. Seven Release samples per version, median:

| Work | PR #44 | Current |
| --- | ---: | ---: |
| Trusted backend reads | 202 | 1 |
| Successful trusted writes | 400 | 400 |
| Envelope candidate encodings | 400 | 400 |
| Timed authority work, ms | 97.85 | 70.15 |
| Whole test-process user / system CPU, seconds | 0.15 / 0.02 | 0.12 / 0.02 |

Normal replay reuses a freshly inspected or successfully written authority revision; registration and explicit recovery still inspect storage. These measurements isolate authority coordination and work counts, not real Keychain latency. Gates, exact outcomes and structural counts enforce responsiveness and write bounds without asserting wall-time improvements.

Evidence: `/tmp/lifecycle-final-core.log`, `/tmp/lifecycle-final-release.log`, `/tmp/lifecycle-final-boundaries.log`, `/tmp/lifecycle-races-summary.json`, `/tmp/lifecycle-races-*.log`, `/tmp/lifecycle-profile-{baseline,current}.json`, `/tmp/lifecycle-final-{mac,tv}-build.log`, `/tmp/lifecycle-final-artifact.json`, and `/tmp/lifecycle-final-source.json`. Frozen Swift hashes matched verification, repetitions and builds. Earlier development failures are excluded from these acceptance totals.

Desktop UI runtime checks remain **blocked at the user's instruction**. Live Bonjour/LAN discovery, physical Apple TV and tvOS simulator execution were not run. The six full-suite skips cover three unrelated catalog profiles, live discovery, real Codex publication and worker-supervision profiling. Isolated loopback TLS tests did run. Worker/checker/shader sources, artifacts and locks are unchanged; their separate Python, checker release, compile-all-Metal and GPU-profile suites were not rerun. Linux CI, network messages and journal/envelope formats are unchanged. No live installation, request enabling, merge or deployment occurred.


## PR #45 follow-up — target recovery and listener admission (2026-11-07)

Trusted cancellation obligations are recorded for every admitted target before fallible notification. Exact reservation receipts unwind partial pre-commit failures without clearing durable or newer fences. Inspection receipts are separate from cancellation receipts: an unrelated drain cannot clear a failed or missing inspection. Newly introduced targets join known pending obligations before fresh inspection awaits, so a failed replacement cannot disappear from the removal quorum. Successful removals require checked, unique service receipts; the duplicate-key protection is defensive rather than evidence of a reproduced public crash.

Cross-authority replacement fences the target, drains its old cancellation/removal obligations and checks process settlement before changing registration. Authority lanes are released across predecessor waits. Departure admission excludes new obligations and conflicting same-service registration; cancellation catches up the retained old registration. Same-authority transport replacement continues reusing successful applications. Unresolved metadata, ownership and settlement evidence prevents handoff and retains its recovery pins.

Retry Recovery completes the requester's eligible local journal/deletion work before visiting other targets. Nonrecursive target recovery and explicit partial-recovery results preserve progress while naming unresolved services. Ended registration lifetimes are withdrawn even when no binding was accepted; Retry cannot activate a shut-down failed candidate. Listener starts share one generation-scoped operation with independent cancellable waiters; stop invalidates it without reporting an ordinary sleep transition as a startup failure.

Approval-write failures inspect actual trusted bytes under mutation ownership. A confirmed predecessor permits the same live pairing to retry; an exact committed candidate is retained and delivered if still eligible. Conflicting or unreadable readback retains storage, the initiating error and inspection recovery. Transport failures remain visible alongside trusted diagnostics, and error publication uses explicit identity instead of message substrings. Recovery blockers take precedence over ownerless reconnect guidance; new ownerless dispatch remains paused. Retired reservation and inspection receipts are pruned.

Final-source validation on the same macOS/Xcode host:

- Full Swift core/native and packaged-resource suite: **531 tests, 6 opt-in skips, zero failures**, including the local authoring and Metal fixtures; **25 local scenes** verified.
- Final Debug/full and focused Release selections cover **62 trusted-state tests, zero failures**, covering isolated TLS approval, reapproval, uncertain write outcomes, target failure, handoff and lifecycle boundaries.
- **20 optimized repetitions, 980 executions, zero failures**, including the suspended-teardown and ownerless-publication regressions. Subprocesses have bounded deadlines.
- Both unsigned Release app builds succeeded. Native `library artifact-info --json` verified the packaged checker identity without Python. Runtime/test source hashes remained fixed during final verification.
- Structural assertions retain zero encoding for ineligible operations, exact trusted bytes, one initial backend read, two encodings/writes per normal revoke/removal, and zero retired reservations, obligations or departures. Healthy replay retains one live target/inspection entry.

An earlier full run failed the existing suspended-teardown assertion that revocation had not stopped its worker. Baseline source already stops matching work; five isolated baseline and five current runs passed that timing-sensitive assertion. The fixture now witnesses the stop handler before suspension and retains its gated no-premature-cleanup check. Production termination behavior was not changed. Earlier development failures are excluded from the acceptance totals above.

The identical 200-revocation fixture ran in fresh Release builds of merged PR #45 (`31b14c5`, runtime source `b6857f0`) and this change. Seven alternating samples per version used the same compiler, injected backend and `/private/tmp` filesystem; medians:

| Work | PR #45 | Current |
| --- | ---: | ---: |
| Trusted backend reads | 1 | 1 |
| Successful trusted writes | 400 | 400 |
| Envelope candidate encodings | 400 | 400 |
| Timed authority work, ms | 66.50 | 68.45 |
| Whole-process user / system CPU, seconds | 0.122 / 0.025 | 0.124 / 0.024 |

These timings describe the synthetic fixture, not real Keychain latency. Gated responsiveness and work counts enforce the contracts; CI has no timing threshold.

Evidence: `/tmp/pr46-final-{core,release}.log`, `/tmp/pr46-race-status.json`, `/tmp/pr46-races-*.log`, `/tmp/pr46-profile-{baseline,current}.json`, `/tmp/pr46-final-{mac,tv}-build.log`, `/tmp/pr46-final-artifact.json`, `/tmp/pr46-final-source.json`, and `/tmp/pr46-teardown-counterexample.json`.

Desktop UI runtime checks remain **blocked under the user's instruction**. Live Bonjour/LAN discovery, physical Apple TV and tvOS simulator execution were not run. Worker/checker/shader sources and artifact locks are unchanged; their separate Python, checker-release, compile-all-Metal and external GPU-profile suites were not rerun. The core Metal fixtures did run. Linux CI, network messages and persisted formats are unchanged. No live installation replacement, request enabling, merge or deployment occurred.


## PR #46 follow-up — queued revocations and recovery boundaries (2026-11-07)

This change starts from merged PR #46, `5507e8c7a2048fd81dbc3def6e0dc940e602d3fd`. New revocations wait outside the authority lane until active departure tickets settle. They prepare no candidate and reserve no device before admission. Duplicate callers share one durable intent and write pair; each queued caller can cancel independently. Ready revocations precede later departure preparations. On successful transfer the old authority removes the moved target before admitting queued revocations; on cancellation it retains that target. Queued revocations are provisional until the trusted write, rather than accepted cancellation obligations that may disappear during transfer.

Departure tickets bind service and registration identities and atomically validate activation. Trusted inspection includes still-registered departing targets, and a new or inconclusive inspection invalidates prepared activation. Cancellation rereads an unknown baseline and retains an inspection failure if that read fails. Departure coordination bypasses pending registrations it must unblock, without holding both authority lanes; the opposing-transfer regression witnesses both queued replacement generations before releasing its gates. Earlier durable cancellation and shared-removal obligations still settle before transfer. A locally applied cancellation does not justify ignoring another required target's failed shared removal. The independently unrelated public-path claim in review item #9 remains qualified; the implementation now scopes departure results by the target's actual obligations.

Local metadata recovery and trusted recovery attempt independent safe work and report bounded partial outcomes. Failed local recovery neither suppresses a fresh approvals inspection nor falsely counts the requester as recovered. In-flight retries and explicit recovery keep publication waiters pending until their result is known. Stable blockers still report recovery. Verified healthy publication ownership can continue through transfer, and transfer completion/cancellation schedules a coalesced wakeup for eligible work.

Shutdown stops transport immediately and returns an idempotent lifetime-scoped withdrawal receipt internally. Independent receipt waiters can cancel without abandoning authority withdrawal; stale lifetimes cannot clear an explicit reactivation. Secret cleanup awaits that receipt instead of issuing a second withdrawal. Superseded preparation returns `.superseded`, while actual cancellation and the selected normal stop outcome retain their behavior. Departure cleanup can close an abandoned ticket by identity without its weak service. Exact recovery subscriptions are invalidated and removed on settled departure, so delayed notifications and later faults cannot repin an obsolete authority. Required evidence and recovery pins remain retained.

Successful inspection forwards existing intent-specific diagnostics to its exact targets. Shared intent views, backend reads and deterministic failure selection replace duplicated construction; approval uncertain-write readback retains its separate semantics. Successful inspection schedules its own wakeup; the redundant replay-success broadcast/receipt map, unreachable guards and unused reservation overload are removed. Inspection epoch validation remains in place.

Validation against the frozen final source:

- Full Swift core/native and packaged-resource suite: **552 tests, six opt-in skips, zero failures**. `HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore` verified **25 local scenes**.
- Focused optimized selection: **94 tests, zero failures**, including trusted state, publication waiting, ownership boundaries, isolated TLS and packaged resources.
- Twenty optimized repetitions of 71 gated lifecycle, transfer, recovery, publication and isolated TLS tests: **1,420 executions, zero failures**. Gates witness admission before release; backstops bound incomplete tasks.
- The real Mac model partial-recovery counterexample is maintained in `tools/check_mac_requests_recovery.py`. It passed under system Python 3.9 and the current interpreter with temporary storage, no listeners, Keychain writes or desktop UI. It proves accepted settings arrive through `localUpdates()` even when Retry reports partial recovery. Normal stop/start outcome tests also remain unchanged and pass.
- Both unsigned Release app builds succeeded. The built Mac app's native `library artifact-info --json` verified the unchanged checker **1.1.1**, interface **1**, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.
- Frozen runtime/test hashes matched final Debug, Release, repetitions, headless model checks and app builds. An initial new-fixture failure used a noncanonical recovery path; it was corrected before final acceptance runs. Earlier development results are excluded from these totals.

The identical 200-revocation workload ran in separately built Release versions of merged PR #46 and this change, using the same compiler, injected trusted backend and `/private/tmp` filesystem. Seven alternating samples per version, medians:

| Metric | Merged PR #46 | Follow-up |
| --- | ---: | ---: |
| Trusted reads | 1 | 1 |
| Trusted writes | 400 | 400 |
| Candidate encodings | 400 | 400 |
| Workload elapsed | 67.54 ms | 66.57 ms |
| Process user CPU | 123.46 ms | 122.20 ms |
| Process system CPU | 23.38 ms | 22.82 ms |
| Voluntary context switches | 3 | 3 |
| Involuntary context switches | 1845 | 1686 |

Context switches are process-level measurements, not counts of service scheduling calls. Admission waits use continuations and existing coalesced scheduling rather than polling. Current gated success/cancellation cases each completed 128 unrelated request-service status reads in 2.63–2.97 ms while transfer I/O remained held, with zero trusted writes/encodings and no extra trusted reads. Structural assertions cover two successful writes per normal revocation, zero rejected-candidate encoding, empty retired admissions/obligations, and bounded retained targets/subscriptions. These measurements impose no CI timing threshold.

Evidence: `/tmp/pr47-final-{core,release,mac-build,tv-build,model39,model-current}.log`, `/tmp/pr47-race-status.json`, `/tmp/pr47-races-*.log`, `/tmp/pr47-profile-{baseline,current,gated}.json`, `/tmp/pr47-final-artifact.json`, and `/tmp/pr47-final-source.json`. The baseline archive at `/private/tmp/pr47-profile-baseline` matches `5507e8c`; the maintained headless check is reproducible from the repository after building Debug tests.

Desktop UI runtime checks remain **blocked under the user's instruction**. Live Bonjour/LAN discovery, real Codex publication, physical Apple TV and tvOS simulator execution were not run. The six core skips cover three unrelated catalog profiles, live discovery, real Codex publication and worker-supervision profiling. Isolated loopback TLS and local core Metal/GPU fixtures did run. Worker/checker/shader sources and artifact locks are unchanged; their separate Python worker, checker-release, compile-all-Metal and external GPU-profile suites were not rerun. Linux CI, network messages and persisted envelope/journal formats are unchanged. No live installation replacement, request enabling, merge or deployment occurred.

## PR #47 follow-up — admission and recovery boundaries (2026-11-08)

This change starts from merged PR #47, `64e057e83c9adb44600332dfe88f44df836e4df1`. Authority admission now distinguishes client actions, replacement activation, new departure preparation and internal progress. Replay, receipt settlement, inspection completion and withdrawal cannot wait behind registrations they must unblock. Ready revocations have FIFO priority over later departure preparation and unstarted activation. Waiting revocations remain provisional until transfers settle; cancelled waiters prepare no candidate. The next eligible waiter receives the lane directly, with indexed cancellation and no broadcast wakeup loop. Latest-admitted replacement ordering, explicit re-registration for superseded servers and the normal stop outcome remain intact.

Departure preparation records its trusted baseline, exact registration and empty obligation set. Unchanged successful reads preserve it; changed or inconclusive evidence invalidates it before activation. Target inspection receipts are consumed by departure and recovery decisions. An accepted registration can supply inspection evidence only while its baseline and target registrations still match; supersession supplies no receipt. Exceptional activated-but-unresolved departure handling closes the live admission gate, retains exact obligations/pins and exposes a typed receipt-recovery failure. Its regression injects the invariant failure; no reachable production producer of that state has been established.

Recovery admission refuses an active requester before either phase. Once admitted, local completion, refusal, ordinary failure and non-task maintenance interruption are explicit target outcomes. Only actual task cancellation aborts the remaining preparation. A concurrent Detach cannot masquerade as user cancellation or suppress an independent approvals inspection. Failed/interrupted targets keep their application suppression and original diagnostics while other safe work completes. The recovery pass retains its publication waiters until its outcome is known. A healthy transfer also retains new publication waiters, required revoked-work cleanup keeps priority, and loss of the last host rejects new pending publications even while already admitted work finishes.

Validation used the frozen runtime/test/helper manifest `/tmp/pr48-final-source.json`:

- Full Swift core/native and packaged-resource coverage: **564 tests, six opt-in skips, zero failures**, with **25 local Metal scenes** verified at catalog revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5` (`HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore`).
- Focused Release selection: **106 tests, zero failures**, including trusted state, recovery, publication, isolated TLS and packaged resources.
- Twenty optimized repetitions of 83 admission, lifecycle, recovery, publication and isolated TLS tests: **1,660 executions, zero failures**. Both opposing-transfer regressions witness queued/preparing generations on both sides before releasing gates. Task completion must precede a bounded backstop; cancelling a stalled receipt cannot turn a timeout into success.
- Maintained Release contention coverage passed with 50, 100 and 200 queued actions, plus cancelled head/middle/tail actions. Structural assertions cover zero pre-admission encoding/writes, exact retained approvals, one write pair per completed revoke, empty retired queues/obligations and linear grant/advance counts.
- The real Mac model headless partial-recovery check passed under system Python **3.9** and the current interpreter. Accepted settings still arrive through observation after partial recovery. This check uses isolated temporary storage and does not run desktop UI.
- Both unsigned Release app builds succeeded with Xcode **27.2** / Apple Swift **6.4.2**. The built Mac app's `library artifact-info --json` verified unchanged checker **1.1.1**, interface **1**, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.
- Frozen hashes matched Debug, Release, app builds, headless checks and final repetitions/profiles. During development, the existing later-departure priority test identified an admission-priority omission; it was corrected before these final runs. Earlier development results are excluded from acceptance totals.

Release profiling compared an isolated exact archive of merged PR #47 against the frozen current source, using the same compiler, `/private/tmp` filesystem and injected in-memory trusted backend. Seven alternating samples per version retained one initial trusted read and **400 encodings / 400 writes** for 200 sequential revocations:

| Sequential median | Merged PR #47 | Follow-up |
| --- | ---: | ---: |
| Workload elapsed | 72.36 ms | 78.34 ms |
| Process user CPU | 126.49 ms | 133.29 ms |
| Process system CPU | 29.94 ms | 32.67 ms |
| Process wall time | 157.32 ms | 163.26 ms |

An identical optimized queued harness also ran seven alternating samples at each size. It creates two registered targets, holds transfer inspection, queues actions in witnessed order, performs 128 unrelated status queries, then releases transfer. Queue construction intentionally waits for admission receipts; drain time starts when the transfer gate opens. Each version used **two registration reads**, **2N encodings** and **2N writes**, with no additional read while queued or replaying its own accepted writes.

| Queued count | Baseline drain | Follow-up drain | Follow-up resumes | Follow-up advances | Follow-up 128 status queries while held |
| --- | ---: | ---: | ---: | ---: | ---: |
| 50 | 12.76 ms | 13.41 ms | 152 | 255 | 3.33 ms |
| 100 | 32.60 ms | 37.60 ms | 302 | 505 | 3.27 ms |
| 200 | 103.19 ms | 136.89 ms | 602 | 1005 | 2.25 ms |

The current sequential and drain medians were higher; no throughput improvement is claimed. The measured queue operations grow linearly, and correctness/structural assertions impose no CI timing threshold. The unmodified baseline has no resume counter, so its resume/advance counts are unavailable. Process context switches in the raw profiles are distinct from admission resumes. Exact samples and CPU/context-switch data are retained in `/tmp/pr48-sequential-{baseline,current}.json` and `/tmp/pr48-queued-summary.json`; repeat results are in `/tmp/pr48-race-status.json`. Both optimized harnesses use identical workload source and differ only in the linked core objects.

Desktop UI runtime checks remain **blocked by the existing user instruction**. Live Bonjour/LAN, a real Codex publication fixture, physical Apple TV and tvOS simulator execution were not run. The six core skips comprise three catalog performance fixtures, live Bonjour, real Codex publication and the separate worker-supervision idle profile. Worker/checker/shader implementation and checker locks are unchanged; separate full Python worker, checker-release, compile-all-Metal and external GPU-profile suites were not rerun. Linux CI and network/persisted formats are unchanged. No live installation was replaced, requests enabled, merge or deployment performed.


## PR #48 follow-up — recovery completion and departure evidence (2026-11-21)

This change starts from merged PR #48, `d80b980fd59f356bb8c2835c7ab523ecf261b90e`. Each service produces an attempt-scoped local recovery receipt, preserving its typed initiating error and metadata/ownership generation. Overlapping callers join one trusted pass with independent cancellation. A target joins its actual local phase, rather than treating a caller already awaiting trusted recovery as refused. Cancelled local phases which are still settling remain interrupted target outcomes; they cannot cancel an unrelated requester's pass. Last-waiter cancellation removes unadmitted authority preparation before another backend read or candidate encoding. Local-only persistence failures retain their original fault identity/generation; partial results describe independently completed and unresolved phases.

Application recovery membership follows outstanding intent/target obligations. A failed local recovery with no revocation intent does not retain the service as another caller's retry target. Suppression carries its attempt, generation and bounded diagnostic. Successful local recovery cannot clear a newer application blocker, and replay completion checks required applications/removal receipts even when no earlier diagnostic was recorded. Persisted intents and device fences remain retained until their matching applications and finalization complete.

Known approval writes and compatible removals advance prepared departure evidence. Unknown changes and inconclusive inspections invalidate it. Departure permits cover the complete backend read and target-notification window; activation waits asynchronously outside both authority lanes and revalidates before switching registration. Exact old-authority recovery endpoints survive service replacement and are attached to blocked registration proposals, so the existing Retry Recovery action can retire verified receipts without a successful new binding. Their local rows retain the original journal URL; they never substitute the replacement's directory. Unverifiable obligations retain their pins and manual-repair guidance. The exceptional post-activation state remains defensive fault-injection coverage: no normal production producer has been established. Likewise, the injected read/target failures exercise stale-evidence prevention without claiming an observed unsafe production activation.

Ownerless publication waiters pause during active work/recovery rather than creating sticky checkout-recovery failures. Idle recovery errors retain precedence, genuine storage faults remain actionable, and a suspended failure helper cannot silently leave a waiter pending. Already admitted work continues. Non-task registration interruption has registration-specific guidance. Admission regressions now use asynchronous preparation/reservation gates instead of blocking isolated service actors; no two-core runner failure is claimed or available for this pass.

Validation against the final frozen source manifest `/tmp/pr49-final-source.json` (98 runtime/test/app Swift files):

- Full Swift core/native and packaged-resource suite: **579 tests, six opt-in skips, zero failures**. Local Metal/GPU fixtures verified **25 scenes** at catalog revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5` with `HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore`.
- Focused Release suite: **137 tests, zero failures**, covering trusted state, publication/recovery boundaries, packaged resources and isolated TLS/client recovery.
- **Twenty optimized strict-pool repetitions of 90 tests: 1,800 executions, zero failures.** Gates witness actual queue/inspection admission; backstops and task cancellation cannot turn a deadlock into success. Coverage includes opposing transfers, exact receipts, failed inspections, shared-pass cancellation, queued cancellation before I/O and normal stop/supersession counterexamples.
- Maintained headless Mac-model partial-recovery checks passed using system Python **3.9.6** and current Python **3.15.0**. They use isolated storage, no production approvals, listeners or desktop UI. Accepted settings continue arriving through observation.
- Both unsigned Release app builds succeeded with Xcode **27.2** / Apple Swift **6.4.2**, using temporary DerivedData `/tmp/HolodeckPR49Validation`. Packaged native `library artifact-info --json` verified unchanged checker **1.1.1**, interface **1**, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.
- Frozen hashes matched final Debug, Release, app builds, model checks and repetitions/profiles. The complete baseline archive's 106 tracked Swift files were also compared byte-for-byte with `d80b980`. Development runs exposed a typed-persistence-error compatibility regression; it was corrected and the existing identity/generation assertion passes. Earlier development results are excluded from these acceptance totals.

Release profiles used the same compiler and `/private/tmp` filesystem, an injected in-memory trusted backend, isolated real request journals, and seven alternating samples per version. The exact baseline is `/private/tmp/pr49-baseline`. Timing values are medians, with no CI timing threshold or general throughput claim.

For 200 sequential revocations, both versions retained **one trusted read, 400 candidate encodings and 400 trusted writes**:

| Sequential median | Merged PR #48 | Follow-up |
| --- | ---: | ---: |
| Workload elapsed | 67.66 ms | 68.15 ms |
| Process user CPU | 124.81 ms | 125.95 ms |
| Process system CPU | 24.56 ms | 24.49 ms |
| Process wall time | 149.14 ms | 149.80 ms |

The maintained queued workload registers two original-authority targets, holds transfer inspection, admits actions in witnessed order, performs 32 unrelated service-status calls and releases transfer. Queue construction includes deliberate admission waits; drain timing begins at gate release. Both original-authority backends use two reads and 2N encodings/writes. The replacement's separate backend is outside those counters. Grant/advance counts are identical in both versions and grow linearly:

| Actions | Baseline drain | Follow-up drain | Resumes, both | Advances, both | Follow-up 32 status calls while held |
| --- | ---: | ---: | ---: | ---: | ---: |
| 50 | 12.04 ms | 13.65 ms | 152 | 255 | 0.61 ms |
| 100 | 34.21 ms | 34.12 ms | 302 | 505 | 0.75 ms |
| 200 | 115.17 ms | 114.59 ms | 602 | 1005 | 0.79 ms |

Ordinary revocation timings are close to baseline, with mixed small differences. Queued raw process CPU/wall values cover the whole queued test process, not an individual row. Cancelled head/middle/tail tests also pass; rejected candidates encode nothing, and completed normal revocations retain one revoke/removal write pair.

A separate identical optimized fixture fails A's local recovery with no intents, repairs A, then performs 100 explicit retries from B. The counters distinguish reconciler calls from whole local-phase counts. The maintained concurrency regression separately asserts one actual local phase per participating service and one shared trusted pass:

| 100-retry recovery workload | Merged PR #48 | Follow-up |
| --- | ---: | ---: |
| Unrelated A reconciler calls | 200 | 0 |
| Requesting B reconciler calls | 200 | 200 |
| Trusted reads | 100 | 100 |
| Trusted writes | 0 | 0 |
| Candidate encodings | 0 | 0 |
| Metadata replacements | 1 | 1 |
| Retained registered targets | 2 | 2 |
| Workload median | 57.21 ms | 35.10 ms |

This fixture removes the 200 unrelated reconciliation calls while preserving requester recovery and trusted/durable work counts. It does not measure live Keychain latency or network round trips. Structural assertions, rather than timing thresholds, enforce the intended work reduction and bounded queues/targets.

Evidence: `/tmp/pr49-core-acceptance.log`, `/tmp/pr49-release-acceptance.log`, `/tmp/pr49-{mac,tv}-acceptance-build.log`, `/tmp/pr49-model{39,-current}-acceptance.log`, `/tmp/pr49-artifact-acceptance.json`, `/tmp/pr49-races.json`, `/tmp/pr49-race-*.log`, `/tmp/pr49-profile-{raw,summary}.json` and `/tmp/pr49-recovery-profile-raw.json`. The identical standalone recovery workload is `/tmp/pr49-recovery-profile.swift`; queued/sequential structural workloads remain in the test suite.

Desktop UI runtime checks remain **blocked under the user's instruction**. Live Bonjour/LAN, real Codex publication, physical Apple TV and tvOS simulator execution were not run. The six core skips cover three catalog profiles, live Bonjour, real Codex publication and the separate worker-supervision idle profile. Isolated loopback TLS and local Metal/GPU fixtures did run. Worker/checker/shader code and locks are unchanged; their separate Python worker, checker-release, compile-all-Metal and external GPU-profile suites were not rerun. Linux CI, network messages and persisted formats are unchanged. No live installation replacement, request enabling, merge or deployment occurred.


## PR #49 follow-up — recovery admission and evidence boundaries (2026-11-21)

This follow-up uses `d3f16d85e4a9b1c8f08204bef9dd5520602ae5d2` (merged PR #49; tree `d0c4a5af7c759209db23449be09f2302483bd7bb`) as its baseline. Trusted passes seal input admission before replay; later callers keep their immediate local repair and queue for one successor pass. Target recovery epochs invalidate applications before metadata repair, after replay hooks and after application returns. Removal validation and persistence retain the authority lane, so admitted trusted writes finish their actual outcome.

A cached valid receipt now retains the same pass hold as a live receipt. Last-waiter cancellation closes task subscription admission under the waiter lock, then cancels outside it. A cancelled pass drains the local preparation it owns before promoting its successor. Completion reports exclude superseded epochs. Rejected or cancelled successor waiters cannot cancel another caller's active pass.

Destination activation rechecks inspection evidence after reacquiring its lane. A valid snapshot is reused; failed destination inspection retains the source binding. Exact old-authority recovery endpoints share original-target local repair outside authority lanes before checking settlement. Missing targets and unverifiable old receipts remain blocked with manual-repair guidance. The exceptional departure state remains fault-injected coverage: no normal production producer is claimed.

Departure completion assertions now use separately observed, bounded results. Timeout/cancellation fails the test. The replacement publication worker assertion checks its actual `attempts` marker. Existing transport, supersession, opposing-transfer, retained-file and per-TV fencing counterexamples remain covered.

### Frozen-source validation

The final validation snapshot covers 108 tracked Swift files (`/tmp/pr50-final-source.json`); hashes were rechecked after validation. Apple Swift 6.4.2, macOS 27.0.1, Xcode toolchain under `/Applications/Xcode.app/Contents/Developer`. All test work uses isolated temporary state. No live installation was replaced and requests were not enabled.

| Check | Result |
| --- | --- |
| Full Debug core, process, persistence, packaging and native-fixture suite | 588 tests, six skips, zero failures; 120.880 seconds of tests |
| Local native scenes | 25 scenes verified at catalog revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5` |
| Release trusted coordination, isolated TLS/client recovery and packaged-resource selection | 146 tests, zero failures |
| Optimized races with `SWIFT_CONCURRENCY_THREADPOOL_STRICT=1` | 20 runs × 99 tests = 1,980 executions, zero failures; 90-second per-run backstop |
| Actual headless Mac model | Passed on system Python 3.9.6 and current Python 3.15.0; partial recovery updates accepted settings through observation |
| Unsigned Release builds | HolodeckMac for macOS and Holodeck for generic tvOS both succeeded, reconfirmed after the final source changes |
| Bundled artifact identity | Checker 1.1.1/interface 1, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19` unchanged |

Commands:

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore --skip-update
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path HolodeckCore -c release --skip-update --filter 'Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests'
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer /usr/bin/python3 tools/check_mac_requests_recovery.py
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer /opt/homebrew/bin/python3 tools/check_mac_requests_recovery.py
```

Unsigned builds use `/tmp/HolodeckPR50Validation`, `CODE_SIGNING_ALLOWED=NO`, `-disableAutomaticPackageResolution`, and `OTHER_CPLUSPLUSFLAGS=$(inherited) -isystem $(SDKROOT)/usr/include/c++/v1`. They build schemes `HolodeckMac` at `platform=macOS` and `Holodeck` at `generic/platform=tvOS` without launching either app.

### Release comparison against merged PR #49

Seven alternating samples per version/workload use the same compiler and `/private/tmp` filesystem. Trusted backends are injected in-memory stores; request metadata uses real temporary journals. These measurements describe isolated fixture work, not live Keychain latency. Other host work can affect timings; CI asserts structural counts, with no timing threshold or general throughput claim.

| Workload | PR #49 median ms | Follow-up median ms | Structural result |
| --- | ---: | ---: | --- |
| 200 sequential revocations | 70.199 | 73.218 | Both: one read, 400 writes, 400 encodings |
| 100 no-intent recoveries | 62.991 | 71.960 | Both: 100 reads, zero trusted writes/encodings, zero unrelated reconciler calls, 200 requester reconciler calls, one metadata replacement |
| 100 late-caller pairs | 282.801 | 284.446 | Both: 200 local phases, 100 writes/encodings, two targets and zero remaining obligations/pins |

For late-caller pairs, the baseline admitted the late result into an already-replaying pass and completed the first caller using superseded evidence. The follow-up reports the first pass's superseded application and completes the late caller in its successor. Reads/passes change from 100/100 to 200/200 by design; internal admission resumes/advances change from 800/1600 to 2300/4600. The local metadata phase is not repeated. No additional trusted write or envelope encoding is introduced.

| Queued revocations | PR #49 drain ms | Follow-up drain ms | Admission resumes, baseline → follow-up | Admission advances, baseline → follow-up |
| --- | ---: | ---: | ---: | ---: |
| 50 | 13.785 | 14.528 | 152 → 202 | 255 → 355 |
| 100 | 35.885 | 42.293 | 302 → 402 | 505 → 705 |
| 200 | 118.966 | 136.140 | 602 → 802 | 1005 → 1405 |

Both versions retain two reads and exactly two writes/encodings per queued revocation, zero remaining obligations and one remaining target after handoff. The follow-up adds one internal eligibility admission per application; queue bookkeeping remains linear. Each workload also performs 32 unrelated status calls while the handoff is gated, without trusted reads. Cancellation of queued head/middle/tail entries remains covered. No rejected candidate is encoded before admission.

Evidence: `/tmp/pr50-core-final.log`, `/tmp/pr50-release-acceptance.log`, `/tmp/pr50-races.json`, `/tmp/pr50-race-*.log`, `/tmp/pr50-model39-final.log`, `/tmp/pr50-model-current-final.log`, `/tmp/pr50-app-builds-final.json`, `/tmp/pr50-artifact-info.json`, `/tmp/pr50-profile-{raw,summary}.json`, `/tmp/pr50-profile-local-{raw,summary}.json`, `/tmp/pr50-successor-profile.swift`, `/tmp/pr50-compile-profiles.py` and `/tmp/pr50-races-profiles.py`. The baseline archive is `/private/tmp/pr50-baseline`. Earlier development runs are excluded from the final acceptance counts; they exposed and corrected pre-admission cancellation release, exact preparation-blocker clearing and test-gate placement.

### Limits

Desktop UI runtime checks remain blocked by instruction. Live Bonjour/LAN, real Codex publication, physical Apple TV and tvOS simulator execution were not run. The six core skips are three catalog-performance fixtures, live Bonjour discovery, real Codex publication and the separate worker-supervision idle profile. Isolated TLS, headless Mac-model recovery, native fixtures and the unsigned tvOS build did run.

The worker, checker, shader sources, artifact bytes, locks and Linux CI are unchanged. Their separate full Python worker/checker suites, compile-all external shader-library run and standalone GPU profiles were not rerun. The full core run still exercises existing worker/process regressions and the 25 local native scenes. No deployment, merge, live installation replacement or request enabling was performed.


## PR #50 follow-up — recovery ownership and completion boundaries (2026-11-22)

Baseline: merged PR #50, `3437b46d83b50f783d685e0834d2ba3c5ee4495f` (reviewed head `86da7c1`). Validation uses the frozen Swift inventory in `/tmp/pr51-final-source.json`, Apple Swift 6.4.2 and the same compiler/filesystem for both profile versions. Production installation and request enabling were not touched.

### Acceptance and evidence boundaries

- Target-local preparation captures service, authority, registration and generation before suspension. Registration-changing activation releases authority lanes and waits only for this metadata phase. The handoff regression proves that an outstanding trusted-result hold does not extend that wait. Initial binding also obeys this boundary; receipts retain their captured IDs.
- Recovery epochs publish independently of the authority mutation lane. The restored trusted-read regression has no pre-acquired receipt: local metadata preparation starts while registration is gated in its backend read. Exact removal admission protects validated applications through persistence/finalization; the matching target waits for that admitted outcome before preparing metadata.
- One owned attempt supplies its validated cached result, including failure, to requester, trusted and departure paths. Temporary preparation, pending trusted-receipt admission and actual application failures are separate states. Completed local-only repair releases its own preparation state without erasing an independent failure. Late outcomes remain unavailable to an already-sealed pass until a successor admits them.
- Cancellation removes participation on the authority actor before re-entry, and duplicate inputs have explicit arrival order. A cancelled late outcome remains an obligation-based recovery target until a different requester's Retry Recovery can consume it. The deterministic new regression failed before this retention fix and passed afterward; `/tmp/pr51-cancelled-outcome-before.log` is an expected development failure, excluded from acceptance counts.
- Exact departure recovery checks unverifiable obligations before local repair or a backend read. Clean retirement requires current metadata, completed reconciliation and a matching ownership-generation assessment; healthy admitted work may continue. Real original-target storage faults still require local repair. Closed recovery admission queues one shared successor, which cannot activate until the predecessor's owned cancelled local work physically settles.
- Retired cancellation proofs remain ineligible. Defensive tests deliberately violate prepared evidence to exercise the exceptional endpoint; **no normal production producer of that exceptional state or retired-proof finalization failure is claimed**. Missing or changed original evidence remains retained with exact manual-repair guidance.
- Multiwaiter completion signals give each waiter its own cancellation. The test gate preserves deliberately uncancellable settlement work, releases all waiters, and verifies bounded completion. The task-sharing documentation now describes its class.

### Final validation

- Full core, packaged resources and local native fixtures: **603 tests, six opt-in skips, zero failures**. The final test process took 129.715 seconds including incremental build. It verified **25 local scenes** at fixture revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5`.
- Focused final ownership/admission regressions: **16 tests, zero failures**. Final Release selection: **161 tests, zero failures**, including isolated TLS, trusted-state coordination and packaged native-resource checks.
- Optimized race repetitions: **20 × 114 = 2,280 executions, zero failures**, using `SWIFT_CONCURRENCY_THREADPOOL_STRICT=1` and a 90-second failure backstop per run. The selection covers opposing transfers, queued admissions, target recovery, publication holds, cancelled predecessors/successors and the new ownership regressions.
- Maintained headless check against the actual `MacRequestsModel`: passed under system **Python 3.9.6** and current **Python 3.15.0**. It used temporary request storage and no production preferences, approvals or server.
- Both unsigned Release apps built successfully: `HolodeckMac` on macOS and `Holodeck` for generic tvOS, using `/tmp/HolodeckPR51Validation`. No app was installed or launched. Final build times were 99.093 and 12.721 seconds.
- Native `library artifact-info --json` retained checker **1.1.1**, interface **1**, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`. Checker bytes and locks are unchanged.

Reproduction commands:

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore --skip-update
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path HolodeckCore -c release --skip-update --filter 'Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests'
/usr/bin/python3 tools/check_mac_requests_recovery.py
/opt/homebrew/bin/python3 tools/check_mac_requests_recovery.py
```

### Release profiles against merged PR #50

Seven alternating samples per version use the exact archive `/private/tmp/pr51-baseline`, the same filesystem/compiler, injected in-memory trusted storage and real temporary request metadata. These are **not live Keychain measurements**. Timing medians are descriptive: other validation work ran on the host. CI checks structural counts and bounded retention, without timing thresholds.

| Workload | PR #50 median ms | Follow-up median ms | Structural result |
| --- | ---: | ---: | --- |
| 200 sequential revocations | 73.422 | 74.697 | Both: one read, 400 encodings and writes |
| 50 queued revocations | 14.781 | 14.518 | Both: two reads, 100 encodings and writes |
| 100 queued revocations | 41.024 | 41.570 | Both: two reads, 200 encodings and writes |
| 200 queued revocations | 139.167 | 137.159 | Both: two reads, 400 encodings and writes |
| 100 no-intent recoveries | 47.432 | 46.458 | Both: 100 reads, zero trusted encodings/writes, 200 requester reconciliation calls, zero unrelated reconciliation calls |
| 100 late-caller pairs | 274.811 | 273.105 | Both: 200 local phases/passes/reads, 100 encodings/writes, zero final obligations or pins |

The late-caller workload intentionally returns a partial result for each superseded first pass and succeeds through its successor in both versions. The follow-up's median admission resumes/advances were 1900/3800, versus 2303/4606; removing general-lane entry/exit for local preparation reduces bookkeeping without extra trusted I/O. Queued workloads retain linear targeted admission, independent cancellation, zero preparation encodings and the normal two-write revocation/removal contract. Profile counters are not a claim about general throughput.

Evidence: `/tmp/pr51-final-validation.json`, `/tmp/pr51-cancelled-outcome-after.log`, `/tmp/pr51-core-verified.log`, `/tmp/pr51-release-verified.log`, `/tmp/pr51-races.json`, `/tmp/pr51-race-*.log`, `/tmp/pr51-model39-accepted.log`, `/tmp/pr51-model-current-accepted.log`, `/tmp/pr51-app-builds-final.json`, `/tmp/pr51-{mac,tv}-final-build.log`, `/tmp/pr51-artifact-info.json`, `/tmp/pr51-profile-{raw,summary}.json` and `/tmp/pr51-profile-local-{raw,summary}.json`. Drivers and common recovery workloads are `/tmp/pr51-final-validation.py`, `/tmp/pr51-races-profiles.py`, `/tmp/pr51-successor-profile.swift`, `/tmp/pr49-recovery-profile.swift` and `/tmp/pr51-compile-profiles.py`. Earlier development runs are excluded from final totals.

### Explicit limits

Desktop UI runtime checks remain **blocked by the user's instruction**. Live Bonjour/LAN, real Codex publication, physical Apple TV and tvOS simulator execution were not run. The six core skips cover three unrelated catalog profiles, live Bonjour, real Codex publication and the separate worker-supervision idle profile. Isolated TLS, headless Mac-model recovery, local native/GPU fixtures and the unsigned tvOS build did run.

Worker, checker and shader sources, artifacts, locks and Linux CI are unchanged. Their separate full Python worker/checker suites, compile-all external shader-library run and standalone GPU profiles were not rerun. Public/network interfaces and persisted envelope/journal formats are unchanged. No live installation replacement, request enabling, merge or deployment was performed.


## PR #51 follow-up — recovery reuse and activation boundaries (2026-11-22)

Baseline: merged PR #51, `5db3d5cb9d56b7e950c99784ba4ad6b3f4791234`, whose tree `508d4adec260138d1a7ac588a0e428bc3459b3f0` matches reviewed head `354c4f6`. The frozen inventory `/tmp/pr52-final-source.json` covers 111 Swift files. Validation and profiles use Apple Swift 6.4.2 on the same filesystem. Production installation, approvals and request enabling were untouched.

### Recovery and ownership boundaries

- Fresh Retry admission discards an unowned cached local result before establishing new requester ownership. Existing logical retries and trusted-pass holds still share validated success or failure. A comparison against the unchanged optimized baseline reproduces a failed first Retry with zero new local phases; the follow-up succeeds on that first Retry with one new local phase.
- Coordinator target installation is staged before the service publishes the exact registration. Recovery fences the published target even while `configure` has not returned. Unpublished candidate membership is unwound; a published target remains fenceable after a later configuration error. Local repair still runs without acquiring the general trusted-mutation lane.
- Activation rechecks source ownership on the service actor immediately before changing its binding, after any local-preparation wait. Failed original-target repair retains the old authority and initiating diagnostic. Early handoff returns typed setup-pending guidance without creating a departure or accepting default preferences; initialization alone does not activate that rejected replacement, and an explicit registration retry succeeds.
- Retirement evidence tracks registration, execution/process identity and ownership/recovery generations rather than ordinary metadata revisions or pending progress commits. One consumable permit orders final admission against relevant state changes. Tests retire clean ownership during real worker progress and an already-admitted unrelated submission, and reject a storage fault arriving after service validation but before authority admission.
- The selected policy intentionally waits for **all retained departure settlement** during trusted recovery. Local work proceeds outside authority lanes, each participant cancels independently, and closed exact jobs drain before their shared successor starts. The exact endpoint reports retained work as settling while that physical work remains active.
- Pending local outcomes retain their exact intent set. Committed-removal finalization prunes only its finished obligation, preserving another intent's pending outcome and independent blockers. Subsequent normal revocation completes with its usual two trusted writes. The retained-removal and exceptional-departure cases use explicit invariant injection; **no normal producer of those exceptional states or legitimate retired-proof finalization path is claimed**.
- Recovery reports preserve validated successful service IDs on generic errors and requester-local failure while respecting an authority's excluded/superseded result. Both compatibility callback adapters validate completion and capture their service weakly; idle-release tests cover registration and handoff adapters.

### Final validation

- Full core, packaged resources and existing native fixtures: **618 tests, six opt-in skips, zero failures**; 160.638 seconds including incremental build. Local rendering verified **25 scenes** at revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5`, and opted-in Metal GPU regressions passed.
- Final focused boundary/lifecycle selection: **24 tests, zero failures**. Final Release selection: **176 tests, zero failures**; 141.593 seconds including build, covering isolated TLS, trusted coordination and packaged resources.
- Optimized races: **20 × 129 = 2,580 executions, zero failures**, with `SWIFT_CONCURRENCY_THREADPOOL_STRICT=1` and a 90-second failure backstop per run. The selection includes opposing transfers, publication holds, late successor admission, paused recovery, token retention and the new registration/retirement cases.
- Maintained headless checks of the actual `MacRequestsModel` passed with system **Python 3.9.6** and current **Python 3.15.0**, using isolated temporary request state and no production preferences, approvals or listeners.
- Both unsigned Release apps built successfully in `/tmp/HolodeckPR52Validation`: `HolodeckMac` for macOS (183.725 seconds) and `Holodeck` for generic tvOS (34.782 seconds). Neither was installed or launched.
- The built app's native `library artifact-info --json` reports unchanged checker **1.1.1**, interface **1**, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.

Reproduction commands:

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore --skip-update
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path HolodeckCore -c release --skip-update --filter 'Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests'
/usr/bin/python3 tools/check_mac_requests_recovery.py
/opt/homebrew/bin/python3 tools/check_mac_requests_recovery.py
```

### Release profiles against merged PR #51

Seven alternating samples per version use injected in-memory trusted storage and real temporary metadata. The unchanged baseline Release products were copied to `/private/tmp/pr52-baseline-products` before rebuilding the follow-up; the cached-failure comparison verifies the expected old/new behavior. Both versions use the same compiler/filesystem. These are **not live Keychain measurements**. Medians are descriptive, and acceptance uses structural counts and bounded state rather than CI timing thresholds.

| Workload | PR #51 median ms | Follow-up median ms | Structural result |
| --- | ---: | ---: | --- |
| 200 sequential revocations | 68.163 | 68.478 | Both: one read, 400 encodings/writes |
| 50 queued revocations | 23.623 | 23.384 | Both: two reads, 100 encodings/writes |
| 100 queued revocations | 63.951 | 64.549 | Both: two reads, 200 encodings/writes |
| 200 queued revocations | 143.038 | 159.675 | Both: two reads, 400 encodings/writes |
| 100 no-intent recoveries | 36.278 | 36.215 | Both: 100 reads, zero trusted encodings/writes, 200 requester reconciliation calls, zero unrelated calls |
| 100 late-caller pairs | 265.265 | 268.007 | Both: 200 local phases/passes/reads, 100 encodings/writes, zero final obligations/pins |
| 200 same-authority registrations | 11.449 | 12.044 | Both: 200 reads, zero encodings/writes, two retained targets, zero obligations/pins/participants |

The 200-item queued median increased in this sample set while the smaller queued medians were similar; no general throughput improvement or timing-equivalence claim is made. Same-authority registration admission resumes/advances remain 600/1200 → 600/1200. Staging adds an exact service-registration preparation hop without an extra trusted read, encoding or write. Queued cancellation and targeted FIFO admission remain covered. No ineligible candidate is encoded; ordinary revoke/removal retains exactly two successful trusted writes. The late-caller workload intentionally returns a superseded first-pass partial result and succeeds through its successor in both versions.

Evidence: `/tmp/pr52-final-validation.json`, `/tmp/pr52-final-focused.log`, `/tmp/pr52-core.log`, `/tmp/pr52-release.log`, `/tmp/pr52-races.json`, `/tmp/pr52-race-*.log`, `/tmp/pr52-model39.log`, `/tmp/pr52-model-current.log`, `/tmp/pr52-app-builds.json`, `/tmp/pr52-{mac,tv}-build.log`, `/tmp/pr52-artifact-info.json`, `/tmp/pr52-profile-{raw,summary}.json` and `/tmp/pr52-cache-profile.json`. Drivers/common workloads are `/tmp/pr52-final-validation.py`, `/tmp/pr52-build-apps.py`, `/tmp/pr52-profiling.py`, `/tmp/pr52-registration-profile.swift`, `/tmp/pr52-cache-profile.swift`, `/tmp/pr49-recovery-profile.swift` and `/tmp/pr51-successor-profile.swift`. Development runs are excluded from final totals; they corrected an asynchronous test assertion and gated the unrelated submission before injecting exceptional recovery.

### Explicit limits

Desktop UI runtime checks remain **blocked by instruction**. Live Bonjour/LAN, real Codex publication, physical Apple TV and tvOS simulator execution were not run. Six skips cover three unrelated catalog profiles, live Bonjour, real Codex publication and the separate worker-supervision idle profile. Isolated TLS, headless Mac-model checks, local native/GPU fixtures and the unsigned tvOS build did run.

Worker, checker and shader code, artifacts, locks and Linux CI are unchanged. Separate full Python worker/checker suites, the compile-all external library run and standalone GPU profiles were not rerun. Public/network contracts and persisted formats are unchanged. No live installation replacement, request enabling, merge or deployment was performed.


## PR #52 follow-up — retirement waits and recovery fences (2026-11-22)

Based on merged PR #52 at `66a4062` (reviewed tree `c197188`). Four reviewable changesets preserve the existing worker/checker/shader implementation and persisted/network formats.

### Activation and recovery invariants

- Verified worker retirement still being saved is a temporary activation wait. Its batch captures exact request/execution identities. Registration releases the authority lane, awaits completion or cancellation/supersession, then revalidates ownership and inspection before changing the binding. Activation admission now shares a synchronous boundary with that final check; an admitted binding transition still finishes its actual outcome.
- Deterministic tests pause real worker retirement persistence after source preparation. Healthy completion accepts the original registration without another user action. A never-launched dispatch remains queued through the wait, cancellation and newer replacement remain effective, Detach retains its own diagnostic, and EIO preserves the accepted authority.
- Pending local outcomes fence the entire target. New required intents extend their covered set. Finalizing an older committed removal removes only that obligation and cannot unblock later revocations before the matching trusted pass accepts the outcome. The regression holds two later durable intents through that boundary.
- Each authority/departure ticket has independent one-shot retirement admission, sharing only the service's invalidatable ownership evidence. Two exceptional old-authority jobs both retire; same-ticket callers share one job; actual storage/ownership changes invalidate stale receipts. The tests explicitly inject exceptional departure and committed-removal states; **no normal producer or legitimate retired-proof finalization path is claimed**.
- Departure diagnostics identify the failed readiness predicate instead of selecting an unrelated global recovery message. Generic trusted failures continue reporting verified local completion while throwing partial recovery; structured authority results remain authoritative.

### Final validation

- Frozen source: **112 Swift files**, unchanged through tests, app builds and profiling.
- Full core, packaged resources and local native fixtures: **628 tests, six skips, zero failures**, 165.009 seconds including build. Verified **25 local scenes** at revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5`; opted-in Metal GPU regression tests passed.
- Final focused boundary selection: **30 tests, zero failures**. Full Release selection: **186 tests, zero failures**, 182.053 seconds including build, including isolated TLS and packaged resources.
- Optimized races: **20 × 139 = 2,780 executions, zero failures**, using `SWIFT_CONCURRENCY_THREADPOOL_STRICT=1` and a 90-second failure backstop per run. Opposing transfers, token retention, publication holds, shared recovery and the new retirement cases remain included.
- Headless checks of the actual Mac request model passed with system **Python 3.9.6** and current **Python 3.15.0** against isolated temporary state.
- Both unsigned Release apps built in `/tmp/HolodeckPR53Validation`: `HolodeckMac` for macOS (202.159 seconds) and `Holodeck` for generic tvOS (30.408 seconds). Neither was installed or launched.
- Built native artifact-info matches PR #52: checker **1.1.1**, interface **1**, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.

### Release comparison

The baseline is a physical APFS copy of the unchanged PR #52 optimized products, retained before rebuilding. Both versions use Apple Swift 6.4.2 on the same filesystem. Seven alternating samples per version use injected trusted backends and real temporary metadata, without production Keychain changes. Values below are descriptive medians in milliseconds, not CI timing thresholds or a general throughput claim.

| Workload | PR #52 ms | Follow-up ms |
| --- | ---: | ---: |
| 200 sequential revocations | 73.993 | 74.756 |
| 50 queued revocations | 14.295 | 14.220 |
| 100 queued revocations | 41.973 | 40.991 |
| 200 queued revocations | 135.688 | 135.468 |
| 100 no-intent recoveries | 39.971 | 41.091 |
| 100 late-caller pairs | 267.391 | 267.326 |
| 200 same-authority registrations | 10.913 | 11.369 |

Structural results preserve normal trusted I/O: sequential revocation uses one read and 400 encodings/writes; queued 50/100/200 workloads use two reads and 100/200/400 encodings/writes. No-intent recovery adds no trusted writes or unrelated local phases; late callers retain 200 passes/local phases/reads and 100 writes/encodings per 100 pairs. Same-authority registration uses 200 reads and zero encodings/writes. Final obligations, pins and recovery participants are zero in completed workloads. Queued resumes/advances remain linear and within structural bounds. Late-caller resume/advance medians are 1903/3806 → 2050/4100; that additional admission work is recorded without claiming an optimization, while pass, phase, trusted I/O and final-retention counts remain unchanged.

A separate seven-sample comparison runs ten gated healthy worker retirements per sample. PR #52 automatically accepts **0/10**, requiring **10** scripted registration retries and **20** destination trusted reads; the follow-up accepts **10/10**, with **0** retries and **10** reads. Median per-sample mean release-to-acceptance latency is 5.001 → 10.372 ms; baseline latency includes the immediate scripted retry, not human response time. Successful automatic waiting retains one verified batch wait and performs no trusted write.

Reproduction:

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore --skip-update
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path HolodeckCore -c release --skip-update --filter 'Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests'
/usr/bin/python3 tools/check_mac_requests_recovery.py
/opt/homebrew/bin/python3 tools/check_mac_requests_recovery.py
```

Local evidence: `/tmp/pr53-final-validation.json`, `/tmp/pr53-app-builds.json`, `/tmp/pr53-final-source.json`, `/tmp/pr53-races.json`, `/tmp/pr53-profile-summary.json`, `/tmp/pr53-retirement-summary.json` and corresponding logs. Six skips are two catalog profiles, directory-reload profiling, live Bonjour/LAN, real Codex publication and the separate worker idle-CPU profile. Desktop UI runtime checks remain **blocked by instruction**. Physical Apple TV/tvOS simulator execution, separate external Python worker/checker suites, compile-all external library checks and standalone GPU-profile runs were not repeated. Existing Swift process regressions and local native/GPU fixtures did run. Linux CI, checker artifacts/locks and worker/shader code remain unchanged; no live installation replacement, request enabling, merge or deployment occurred.


## PR #53 follow-up — handoff waits and recovery fences (2026-11-23)

Based on merged PR #53 at `2e5a00d` (reviewed head `04711c2`). Four commits cover revocation admission/cancellable waits, intent-free recovery fences, shared retirement draining, and binding admission/diagnostics.

### Acceptance and recovery boundaries

- A queued revocation makes an unadmitted departure yield. Activation and yielding share the departure lock; an already-admitted activation still finishes. The accepted source binding remains available, trusted credential removal can proceed while a worker retirement save is stalled, and the registration automatically prepares again after required cancellation settles. No timeout declares persistence or process settlement complete.
- Retirement, local-preparation and source-inspection waits observe cancellation, supersession and departure yielding. Leaving a wait does not cancel its shared recovery or admitted I/O. Internal progress never waits behind dependent client work, including opposing transfers.
- Successful local preparation records a matching pending outcome even before its first obligation. Later intents extend that fence. A later revocation encountering an abandoned outcome joins one automatic trusted validation; failure retains the exact fence and Retry Recovery guidance without spinning. Two gated revocations share one validation pass, and normal revocation still performs two trusted writes.
- Ordinary completion, startup and recovery join one retirement drain. It processes eligible entries to quiescence, preserves newer markers, parks conflicts/errors visibly, and distinguishes verified settlement awaiting metadata from unverified processes. Recovery cannot start an independent retirement loop beside that owner.
- Initial, same-authority and cross-authority production bindings all require atomic lifetime/preparation/ticket admission. Compatibility adapters remain explicit. Direct withdrawal is covered separately from production shutdown, whose existing cancellation/lifetime safeguards remain intact. Internal boundary errors have readable fallback diagnostics. The admitted-pairing expiry test uses an optional asynchronous write-admission hook, avoiding cooperative-pool blocking and timed gate auto-release. The hook is nil for ordinary writes and adds no ordinary suspension or trusted I/O.
- The reported ordinary retirement-overlap producer and production shutdown acceptance were not established by triage. Stale/conflicting retirement handling remains defensive; no normal producer of exceptional departed-registration evidence is claimed.

### Final validation

- Final source inventory: **112 Swift files**. Production sources stayed fixed through core, Release, app builds and profiling. The large-queue structural bound was subsequently expressed per captured target and verified in Release and all seven comparison samples. The admission fixture also passed 30 Debug repetitions; asynchronous admitted-pairing gating passed the strict-executor selection before the final run.
- Full core, packaging and local native/GPU fixtures: **Executed 636 tests, with 6 tests skipped and 0 failures (0 unexpected) in 176.171 (176.283) seconds**, 208.775 seconds including build.
- Focused Release selection, including isolated TLS and packaged resources: **Executed 194 tests, with 0 failures (0 unexpected) in 13.251 (13.275) seconds**, 66.200 seconds including build.
- Optimized races: **20 × 147 = 2,940 executions, zero failures**, with strict cooperative-pool scheduling and a 90-second failure backstop per run.
- Headless checks of the actual Mac request model passed on system Python 3.9 and the current supported interpreter. Verified **25 local scenes** at revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5`; opted-in Metal/GPU regressions passed with the fixture and GPU environment flags shown below.
- Both unsigned Release apps built in `/tmp/HolodeckPR54Validation`: `HolodeckMac` (116.555 seconds), `Holodeck` (14.096 seconds). Neither was installed or launched.
- The built native artifact-info exactly matches PR #53, including checker repository/version/interface/source commit/SHA-256; checker bytes and locks are unchanged.

### Release comparisons

A physical copy of PR #53's optimized products was retained before rebuilding. Seven samples alternate baseline/follow-up on the same filesystem and compiler, using injected trusted backends and real temporary request metadata. These are descriptive median milliseconds, not CI thresholds or a general throughput claim.

| Workload | PR #53 ms | Follow-up ms |
| --- | ---: | ---: |
| 200 sequential revocations | 71.659 | 72.548 |
| 50 queued revocations | 166.015 | 171.153 |
| 100 queued revocations | 345.926 | 354.364 |
| 200 queued revocations | 739.088 | 767.558 |
| 100 no-intent recoveries | 40.784 | 41.431 |
| 100 late-caller pairs | 266.155 | 265.398 |
| 200 same-authority registrations | 11.381 | 10.013 |

Normal trusted I/O is unchanged: 200 sequential revocations use one read and 400 encodings/writes; queued 50/100/200 workloads use two reads and 100/200/400 encodings/writes. No-intent recovery and registration add no trusted writes. Late-caller passes preserve their measured phase and I/O counts. Completed workloads retain no obligations, recovery pins or participants. Queued follow-up revocations apply to both registered targets before handoff resumes; the baseline applies after the departing target leaves. That additional target work is intentional. Resume/advance bounds scale with the captured target count, and measurements remain in the raw comparison; no elapsed-time improvement is assumed.

Ten separately gated worker retirements per sample verify the behavior change: PR #53 removes credentials before releasing retirement in **0/10** cases and needs **10** scripted handoff cancellations/retries; the follow-up removes them in **10/10** cases with **0** retries. Both retain safe settlement and complete the registration after the writer is released. The baseline intervention is scripted, not human response time.

Reproduction:

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore --skip-update
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path HolodeckCore -c release --skip-update --filter 'Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests'
/usr/bin/python3 tools/check_mac_requests_recovery.py
/opt/homebrew/bin/python3 tools/check_mac_requests_recovery.py
```

Local evidence: `/tmp/pr54-final-source.json`, `/tmp/pr54-final-validation.json`, `/tmp/pr54-app-builds.json`, `/tmp/pr54-races.json`, `/tmp/pr54-profile-summary.json`, `/tmp/pr54-retirement-summary.json` and corresponding logs. Desktop UI runtime checks remain **blocked by instruction**. Live Bonjour/LAN, real Codex publication, physical Apple TV and tvOS simulator execution were not run. Separate unchanged Python worker/checker suites, compile-all external library checks and standalone GPU profiles were not repeated. Existing Swift process regressions, isolated TLS and the local native/GPU fixtures did run.

Public/network contracts, persisted formats, Linux CI, checker artifacts/locks and worker/shader implementation remain unchanged. No live installation replacement, request enabling, merge or deployment was performed.


## PR #54 follow-up — activation, replay and retirement (2026-11-23)

Base: merged PR #54, `e00850906c558c23da12f2cbdd5ace56375c9c4e` (reviewed head `fd9788747f96d88a94a4f9da92168f0129953198`). Validation used one frozen source inventory; app production-source hashes match it. No live installation, request enablement, checker artifact, library lock, Linux CI or protocol changes.

Backend reads now precede registration activation admission. One blocking read per authority runs off the cooperative executor, with separately cancellable subscribers. Cancellation, withdrawal, supersession and source-departure yield leave that read owned until completion; obsolete bytes and failures cannot publish. Initial inspection fences restored TV dispatch without granting a binding. Existing accepted bindings remain usable during replacement preparation.

A durable revocation owns its completion independently of its caller. Eligible targets replay immediately; automatic validation and a final replay preserve independent progress and initiating diagnostics. Refreshed outcomes retain automatic-attempt ownership. Validation-protected receipts are released only by the sealed sweep after verified inspection, including repairs discovered by the authority itself. Failed initial inspection retains the proposed target's cancellation evidence without accepting its binding; verified rebinding requires a fresh local receipt.

Yield-path supersession returns the typed superseded outcome. One retirement owner processes eligible entries and parks exact conflicts, retaining their markers and checkout blocker. The mismatch regression deliberately injects inconsistent execution identities: no ordinary producer or original production queue stall is asserted. Retirement errors have one publication owner, and the unused wait overload is removed.

### Acceptance

- Full core/native fixture suite: **649 tests, six expected skips, zero failures**.
- Release trusted/packaging/transport selection: **207 tests, zero failures**.
- Strict cooperative-executor repetitions: **20 × 25 Debug boundary cases = 500**, then **20 × 160 optimized trusted cases = 3,200**, all passing with bounded backstops.
- Python 3.9.6 and current Python 3.15.0 headless Mac-model checks passed.
- Both unsigned Release app builds passed without installing or launching either app.
- Existing local fixtures compiled and rendered all eight test scenes and **25 local authoring scenes** at revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5`; opted-in GPU regressions passed. Native artifact-info still reports checker 1.1.1/interface 1/source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.

Commands used:

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore --skip-update
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path HolodeckCore --skip-update -c release --filter 'Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests'
/usr/bin/python3 tools/check_mac_requests_recovery.py
/opt/homebrew/bin/python3 tools/check_mac_requests_recovery.py
```

App builds used `xcodebuild -project Holodeck.xcodeproj -configuration Release`, DerivedData `/tmp/HolodeckPR55Validation`, `-disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO`, schemes `HolodeckMac` / `Holodeck`, destinations `platform=macOS` / `generic/platform=tvOS`, and literal setting `OTHER_CPLUSPLUSFLAGS=$(inherited) -isystem $(SDKROOT)/usr/include/c++/v1`.

### Release measurements

Seven alternating samples per version used the same filesystem, Apple Swift 6.4.2 and macOS 27.2 SDK. PR #54 optimized products were preserved before editing. These are injected trusted backends and real temporary request metadata, not Keychain latency measurements. Revocation fixtures have idle services and empty request histories: they measure coordination and admission, not Codex execution or GPU throughput. Timings are descriptive medians in milliseconds; regression checks use structural assertions rather than timing thresholds.

The queued comparison compiles the same admitted-write fixture against both versions, with two request-service targets. One approval holds admission while callers queue; that setup write/encoding is excluded from reported revocation counts. Destination reads no longer serve as queue barriers because revocations must preempt their unadmitted handoffs.

| Workload | PR #54 ms | Follow-up ms | Follow-up reads / writes / encodings |
|---|---:|---:|---:|
| 200 sequential revocations | 69.826 | 72.025 | 1 / 400 / 400 |
| 50 queued revocations | 120.318 | 120.000 | 2 / 100 / 100 |
| 100 queued revocations | 261.508 | 270.156 | 2 / 200 / 200 |
| 200 queued revocations | 569.114 | 586.209 | 2 / 400 / 400 |
| 100 intent-free recoveries | 37.744 | 39.521 | 100 / 0 / 0 |
| 100 late-recovery pairs | 266.414 | 270.516 | 200 / 100 / 100 |
| 200 same-authority registrations | 11.142 | 17.139 | 200 / 0 / 0 |

- 50 queued: resumes 351 → 351; advances 604 → 604; 100 verified target applications in both versions.
- 100 queued: resumes 701 → 701; advances 1204 → 1204; 200 verified target applications in both versions.
- 200 queued: resumes 1401 → 1401; advances 2404 → 2404; 400 verified target applications in both versions.

A current-only contention fixture repeated 40 cancelled registrations behind one read: median 309.684 ms across seven samples, **one backend read, zero encodings/writes**, and zero remaining flights/subscribers after acceptance. Tests also verify that a cancelled read's bytes or failure cannot replace a newer accepted trusted write. Final queue obligations are zero; live-target counts reflect the two intentional fixture services. Normal revocation/removal still uses exactly two trusted writes and encodings.

### Evidence and limits

Local evidence: `/tmp/pr55-final-tests.json`, `/tmp/pr55-debug-races.json`, `/tmp/pr55-races.json`, `/tmp/pr55-app-results.json`, `/tmp/pr55-model-results.json`, `/tmp/pr55-profile-raw.json`, `/tmp/pr55-profile-summary.json`, `/tmp/pr55-final-source.json`, `/tmp/pr55-artifact-info.json`, and their matching log files. Acceptance totals exclude development runs and earlier policy/fixture assumptions corrected during integration.

Desktop UI runtime checks remain **blocked by the existing instruction**. Physical Apple TV/tvOS simulator execution, live Bonjour/LAN and real Codex publication were not run. The six skips are the two opt-in catalog profiles, directory reload profile, live Bonjour, real Codex publication and the existing opt-in worker profile. Separate unchanged Python worker/checker suites, external library compile-all and standalone GPU profiles were not rerun. Existing Swift process, packaging, isolated TLS, headless model and local rendering coverage did run.


## PR #55 follow-up — trusted outcomes and withdrawn-target cleanup (2026-11-23)

### Correctness boundaries

Base: merged PR #55, `8e576a5` (reviewed head `b52a52d`, identical tree). The follow-up adds post-write-attempt freshness to uncertain approval readback, atomically checks pending initial authority at installation, reports installed bindings as accepted despite later inspection failures, and prevents obsolete retry candidates from replacing newer bindings.

A failed initial proposal retains exact service, authority, proposal generation and server lifetime. Withdrawal starts one shared background cleanup attempt; it does not reactivate the server or install a binding. Cleanup repairs local metadata, inspects current trusted facts, durably cancels affected requests, verifies retirement, and revalidates current obligations before releasing the retained target. Fresh facts also inspect accepted targets. Failed cleanup retains its original target and Retry Recovery route. Unrelated jobs remain intact. Committed removal receipts can finish exact finalization despite unrelated initial inspection failures; new removal admission remains blocked. A failed recovery save stops retirement mutations before another journal is reconciled.

The regression gates now witness actual read/completion subscription and bounded cancellation results. A separate lone-subscriber test proves caller cancellation cannot abandon durable work. Exceptional committed-removal fixtures are injected invariant coverage, not a claim that every retained finalization state has a normal producer.

### Acceptance results

- Full Swift core/packaging suite: **661 tests, six expected skips, zero failures**, including opted-in local Metal/GPU fixtures.
- Release trusted/transport/packaging selection: **219 tests, zero failures**.
- Strict cooperative-executor repetitions: **20 × 24 Debug = 480** and **20 × 172 Release = 3,440**, all passing (3,920 repeated executions).
- Headless actual Mac-model recovery check passed under Python **3.9.6** and **3.15.0**.
- Both unsigned Release app builds passed. Neither app was installed or launched.
- Existing rendering fixtures verified the eight test scenes and **25 local authoring scenes** at revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5`. Packaged artifact-info remains checker **1.1.1**, interface **1**, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.

Commands:

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore --skip-update
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path HolodeckCore --skip-update -c release --filter 'Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests'
/usr/bin/python3 tools/check_mac_requests_recovery.py
/opt/homebrew/bin/python3 tools/check_mac_requests_recovery.py
```

App builds used `xcodebuild -project Holodeck.xcodeproj -configuration Release`, isolated DerivedData `/tmp/HolodeckPR56Validation`, `-disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO`, schemes `HolodeckMac` / `Holodeck`, destinations `platform=macOS` / `generic/platform=tvOS`, and literal setting `OTHER_CPLUSPLUSFLAGS=$(inherited) -isystem $(SDKROOT)/usr/include/c++/v1`.

### Release measurements

Seven alternating samples used the same filesystem, Apple Swift 6.4.2 and macOS 27.2 SDK. PR #55 optimized products were frozen before editing; standalone fixtures are identical across versions. Injected trusted backends and real temporary metadata measure coordination, not Keychain, Codex or GPU throughput. The revocation fixtures have idle services and empty request histories. Medians below are descriptive milliseconds; regression assertions cover structure and counts, without timing thresholds.

| Workload | PR #55 ms | Follow-up ms | Follow-up reads / writes / encodings |
|---|---:|---:|---:|
| 200 sequential revocations | 72.460 | 74.010 | 1 / 400 / 400 |
| 50 queued revocations | 123.761 | 121.103 | 2 / 100 / 100 |
| 100 queued revocations | 276.649 | 252.556 | 2 / 200 / 200 |
| 200 queued revocations | 574.635 | 566.198 | 2 / 400 / 400 |
| 100 intent-free recoveries | 40.490 | 40.057 | 100 / 0 / 0 |
| 100 late-recovery pairs | 273.761 | 274.324 | 200 / 100 / 100 |
| 200 same-authority registrations | 15.768 | 16.977 | 200 / 0 / 0 |

Reads/writes/encodings match the baseline for every listed workload. Queued workloads retain linear admission bookkeeping: at 50 / 100 / 200 revocations, resumes are 351 / 701 / 1401 and advances 604 / 1204 / 2404, with 100 / 200 / 400 target applications and zero remaining obligations. Setup approval writes are excluded from the queued counts. Normal revoke/removal still uses exactly two trusted writes and encodings.

A current-only cleanup profile repeatedly failed and withdrew 20 initial proposals: median **129.894 ms**, **40 reads, zero trusted writes/encodings**, and zero final retained targets, cleanup tasks, obligations, pins or authority-retention requests across seven samples. This is new cleanup-path coverage, not a baseline latency comparison. The cancelled-registration contention fixture also retains its one raw read, zero encodings/writes and zero final subscribers.

### Evidence and limits

Local evidence: `/tmp/pr56-final-tests.json`, `/tmp/pr56-debug-races.json`, `/tmp/pr56-races.json`, `/tmp/pr56-app-results.json`, `/tmp/pr56-model-results.json`, `/tmp/pr56-profile-raw.json`, `/tmp/pr56-profile-summary.json`, `/tmp/pr56-cleanup-results.json`, `/tmp/pr56-final-source.json`, `/tmp/pr56-artifact-info.json`, and matching logs. Final checks verify the frozen source hashes; totals exclude development runs and the old test expectation moved to pre-admission cancellation.

Desktop UI runtime checks remain **blocked by instruction**. Physical Apple TV/tvOS simulator runtime, live Bonjour/LAN and real Codex publication were not run. The six expected skips are the two catalog profiles, directory reload profile, live Bonjour, real Codex publication and opt-in worker idle-CPU profile. Separate unchanged Python worker/checker suites, external library compile-all and standalone GPU profiles were not rerun. Swift process/packaging, isolated TLS, headless Mac-model and local rendering coverage did run. Linux CI, checker artifacts/locks, public protocols and persisted formats are unchanged. No live installation, request enablement, merge or deployment was performed.


## PR #56 follow-up — trusted write certainty and diagnostic lifetimes (2026-11-24)

### Correctness boundaries

Base: merged PR #56, `40c23ad` (reviewed head `2f79d3e`, identical tree). An admitted trusted write that throws now owns one fresh readback before later mutation or withdrawn-target retirement may use its baseline. Exact candidate bytes prove commitment; exact predecessor bytes prove noncommit. Conflicting or unreadable contents retain the original error, exact candidate/predecessor, intent/target receipts and fences until explicit Retry Recovery. Ordinary writes cannot bypass this uncertainty. Caller cancellation cannot abandon admitted readback or settlement.

Explicit recovery adopts a confirmed candidate exactly once or releases only the matching noncommitted proposal. An approval confirmed during recovery retains its credential and reports that the TV must pair again; no plaintext token is stored or credential rollback attempted. Removal recovery preserves exact application proofs. Cleanup rechecks write-attempt freshness after local awaits, so a concurrent commit-then-error cannot resurrect an old credential or certify retirement from cached contents.

Compatibility binding admission rechecks retirement and local-preparation boundaries in one loop. Registration-test completion has its own bounded probe; timing out a waiter does not abandon admitted activation. Typed diagnostic origins and generations keep backend, target-inspection, cleanup, departure and mutation failures independent. Successful cleanup clears only its exact origin, including the no-intent/no-write path. Unrelated accepted writes preserve unresolved inspection failures. Resolved diagnostics release idle authority retention; bounded rejected-write history does not pin services.

### Acceptance results

- Full Swift core/packaging suite: **676 tests, six expected skips, zero failures**, including opted-in local Metal/GPU fixtures.
- Release trusted/transport/packaging selection: **234 tests, zero failures**.
- Strict cooperative-executor repetitions: **20 × 39 Debug = 780** and **20 × 187 Release = 3,740**, all passing (**4,520 repeated executions**).
- Headless actual Mac-model recovery check passed under Python **3.9.6** and **3.15.0**.
- Both unsigned Release app builds passed. Neither app was installed or launched.
- Existing rendering fixtures verified eight test scenes and **25 local authoring scenes** at revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5`. Packaged artifact-info remains checker **1.1.1**, interface **1**, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.

Commands:

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore --skip-update
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path HolodeckCore --skip-update -c release --filter 'Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests'
/usr/bin/python3 tools/check_mac_requests_recovery.py
/opt/homebrew/bin/python3 tools/check_mac_requests_recovery.py
```

App builds used `xcodebuild -project Holodeck.xcodeproj -configuration Release`, isolated DerivedData `/tmp/HolodeckPR57Validation`, `-disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO`, schemes `HolodeckMac` / `Holodeck`, destinations `platform=macOS` / `generic/platform=tvOS`, and literal setting `OTHER_CPLUSPLUSFLAGS=$(inherited) -isystem $(SDKROOT)/usr/include/c++/v1`.

### Release measurements

Seven alternating samples used the same filesystem, Apple Swift 6.4.2 and macOS 27.2 SDK. PR #56 optimized products were frozen before editing; standalone fixtures are identical across versions. Injected trusted backends and real temporary metadata measure coordination, not Keychain, Codex or GPU throughput. Revocation fixtures have idle services and empty request histories. Medians below are descriptive milliseconds; regression assertions cover structure and counts without timing thresholds.

| Workload | PR #56 ms | Follow-up ms | Follow-up reads / writes / encodings |
|---|---:|---:|---:|
| 200 sequential revocations | 76.630 | 74.538 | 1 / 400 / 400 |
| 50 queued revocations | 118.049 | 115.304 | 2 / 100 / 100 |
| 100 queued revocations | 257.122 | 256.694 | 2 / 200 / 200 |
| 200 queued revocations | 565.873 | 578.911 | 2 / 400 / 400 |
| 100 intent-free recoveries | 41.509 | 42.228 | 100 / 0 / 0 |
| 100 late-recovery pairs | 264.225 | 267.478 | 200 / 100 / 100 |
| 200 same-authority registrations | 14.841 | 15.292 | 200 / 0 / 0 |

Reads/writes/encodings match the baseline for every listed healthy workload. At 50 / 100 / 200 queued revocations, admission resumes remain 351 / 701 / 1401 and advances 604 / 1204 / 2404, with 100 / 200 / 400 target applications and zero final obligations. Setup approval writes are excluded. Normal revoke/removal retains exactly two trusted writes and encodings, with no extra readback.

A current-only profile of **50 revocations whose backend commits then throws on every write** has median **14.298 ms**: **101 reads, 100 actual writes/encodings and 100 readbacks**, with no remaining uncertainty, obligations or recovery pins. The one initial inspection plus one readback per failed admitted write is the selected behavior; this is not a baseline speed comparison. A current-only profile failing and withdrawing 20 initial proposals has median **145.521 ms**, **40 reads, zero trusted writes/encodings**, and zero final retained targets, cleanup tasks, obligations, pins or authority-retention requests. Both profiles passed seven samples. Cancelled-registration contention retains one raw read, zero encodings/writes and zero final subscribers.

### Evidence and limits

Local evidence: `/tmp/pr57-final-tests.json`, `/tmp/pr57-debug-races.json`, `/tmp/pr57-races.json`, `/tmp/pr57-app-results.json`, `/tmp/pr57-model-results.json`, `/tmp/pr57-profile-raw.json`, `/tmp/pr57-profile-summary.json`, `/tmp/pr57-cleanup-results.json`, `/tmp/pr57-write-error-results.json`, `/tmp/pr57-final-source.json`, `/tmp/pr57-app-source.json`, `/tmp/pr57-artifact-info.json`, and matching logs. Final checks verify frozen source hashes; acceptance totals exclude development runs and the separate retirement-invariant preflight.

Desktop UI runtime checks remain **blocked by instruction**. Physical Apple TV/tvOS simulator runtime, live Bonjour/LAN and real Codex publication were not run. The six expected skips are two catalog profiles, directory reload profile, live Bonjour, real Codex publication and opt-in worker idle-CPU profile. Separate unchanged Python worker/checker suites, external library compile-all and standalone GPU profiles were not rerun. Swift process/packaging, isolated TLS, headless Mac-model and local rendering coverage did run. Linux CI, checker artifacts/locks, public protocols and persisted formats are unchanged. No live installation, request enablement, merge or deployment was performed.


## PR #57 follow-up — replay admission and superseded cleanup diagnostics (2026-11-24)

### Correctness boundaries

Base: merged PR #57, `17b3ef4` (reviewed head `9afb270`, identical reviewed implementation). Replacing an uninspected proposal ends only that proposal's cleanup diagnostic and generation. Delayed callbacks cannot republish its failure or erase a successor's diagnostic. Successful registration retires the current cleanup origin through the existing exact-ID path. Independent reconciliation entries and their service pins remain until explicit recovery verifies them; clearing an obsolete diagnostic never discards ownership evidence.

Replay now rechecks trusted-write certainty under progress ownership after application hooks return, alongside target identity and recovery epoch. Uncertainty uses one shared completion path, retains intents/fences/receipts, and does not create a target-application failure. Work already admitted before another write becomes uncertain completes its cancellation outcome; removal still requires verified certainty. Registration timeout coverage now independently awaits and checks the completed ticket after releasing admitted activation.

Authorization policy is unchanged. The transport's cached credential remains valid while revocation outcome is unknown, but submit, answer, activation and delivery mutations are fenced by the request service. Read-only status remains available with requests disabled. New end-to-end admission coverage exercises exact duplicate submissions as well as all mutation operations. Confirmed noncommit preserves the same credential; confirmed revocation invalidates it. Unknown outcomes do not manufacture permanent revoked responses.

### Acceptance results

- Full Swift core/packaging suite: **681 tests, six expected skips, zero failures**, including opted-in local Metal/GPU fixtures.
- Release trusted/transport/packaging selection: **239 tests, zero failures**; focused Debug trusted selection: **208 tests, zero failures**.
- Strict cooperative-executor repetitions: **20 × 44 Debug = 880**, **20 × 192 Release = 3,840**, plus **20** isolated in-flight-submission/revocation regressions, all passing (**4,740 repeated executions**).
- Headless actual Mac-model recovery checks passed under Python **3.9.6** and **3.15.0**.
- Both unsigned Release app builds passed. Neither app was installed or launched.
- Existing rendering fixtures verified eight test scenes and **25 local authoring scenes** at revision `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5`. Packaged artifact-info remains checker **1.1.1**, interface **1**, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.

Commands:

```sh
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer NSUnbufferedIO=YES HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1 swift test --package-path HolodeckCore --skip-update
env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer NSUnbufferedIO=YES swift test --package-path HolodeckCore --skip-update -c release --filter 'Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests'
/usr/bin/python3 tools/check_mac_requests_recovery.py
/opt/homebrew/bin/python3 tools/check_mac_requests_recovery.py
```

App builds used `xcodebuild -project Holodeck.xcodeproj -configuration Release`, isolated DerivedData `/tmp/HolodeckPR58Validation`, `-disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO`, schemes `HolodeckMac` / `Holodeck`, destinations `platform=macOS` / `generic/platform=tvOS`, and literal setting `OTHER_CPLUSPLUSFLAGS=$(inherited) -isystem $(SDKROOT)/usr/include/c++/v1`.

### Release measurements

Seven alternating samples used the same filesystem, Apple Swift 6.4.2 and macOS 27.2 SDK. PR #57 optimized products were frozen before editing; standalone fixtures are identical across versions. Injected trusted backends and real temporary metadata measure coordination, not Keychain, Codex or GPU throughput. Revocation fixtures have idle services and empty request histories. Medians below are descriptive milliseconds; regression assertions cover structural counts without timing thresholds.

| Workload | PR #57 ms | Follow-up ms | Follow-up reads / writes / encodings |
|---|---:|---:|---:|
| 200 sequential revocations | 79.362 | 77.124 | 1 / 400 / 400 |
| 50 queued revocations | 120.761 | 118.361 | 2 / 100 / 100 |
| 100 queued revocations | 259.031 | 255.039 | 2 / 200 / 200 |
| 200 queued revocations | 595.453 | 581.735 | 2 / 400 / 400 |
| 100 intent-free recoveries | 48.051 | 48.208 | 100 / 0 / 0 |
| 100 late-recovery pairs | 299.908 | 289.480 | 200 / 100 / 100 |
| 200 same-authority registrations | 21.971 | 25.033 | 200 / 0 / 0 |

Every healthy workload retains its baseline read/write/encoding counts. Normal revoke/removal still uses two trusted writes and encodings with no extra readback. At 50 / 100 / 200 queued revocations, admission resumes remain 351 / 701 / 1401 and advances 604 / 1204 / 2404, with 100 / 200 / 400 verified target applications and zero final obligations. Setup approval writes are excluded.

Current-only profiles passed seven samples each:

- Twenty failed-cleanup / failed-replacement / successful-registration / explicit-recovery cycles: median **1405.909 ms**, **81 reads, zero trusted writes/encodings**, zero final obsolete diagnostics, uninspected entries, cleanup tasks, obligations or recovery pins. Genuine reconciliation evidence is repaired before expecting pin release.
- Twenty failed and withdrawn initial proposals: median **499.827 ms**, **40 reads, zero trusted writes/encodings**, and zero final retained targets, cleanup tasks, obligations or pins.
- Fifty revocations committing then throwing on every write: median **89.606 ms**, **101 reads, 100 writes/encodings and 100 readbacks**, with no final uncertainty, obligations or pins. This preserves exactly one fresh readback per failed admitted write.

These are path/retention checks, not baseline latency claims. Cancelled-registration contention retains one raw read, zero encodings/writes and zero final subscribers.

### Evidence and limits

Local evidence: `/tmp/pr58-final-source.json`, `/tmp/pr58-app-source.json`, `/tmp/pr58-final-tests.json`, `/tmp/pr58-debug-races.json`, `/tmp/pr58-races.json`, `/tmp/pr58-inflight-races.json`, `/tmp/pr58-app-results.json`, `/tmp/pr58-model-results.json`, `/tmp/pr58-profile-raw.json`, `/tmp/pr58-profile-summary.json`, `/tmp/pr58-replacement-results.json`, `/tmp/pr58-cleanup-results.json`, `/tmp/pr58-write-error-results.json`, `/tmp/pr58-artifact-info.json`, and matching logs. Final checks verify frozen source hashes. Incomplete development selections with buffered output are excluded; final runs use unbuffered logs and process deadlines. The existing gated-submission case passed frozen-baseline/current isolation, the full acceptance suite and twenty final repetitions; no separate production defect is asserted from the incomplete runs.

Desktop UI runtime checks remain **blocked by instruction**. Physical Apple TV/tvOS simulator runtime, live Bonjour/LAN and real Codex publication were not run. Six expected skips cover two catalog profiles, directory reload profile, live Bonjour, real Codex publication and the opt-in worker idle-CPU profile. Separate unchanged Python worker/checker suites, external library compile-all and standalone GPU profiles were not rerun. Swift process/packaging, isolated TLS, headless Mac-model and local rendering coverage did run. Linux CI, checker artifacts/locks, public protocols, persisted formats and supervision policy are unchanged. No live installation, request enablement, merge or deployment was performed.


## PR #58 follow-up — retained cancellations and recovery completion (2026-11-24)

### Correctness boundaries

Base: merged PR #58, `316e894` (reviewed head `8719850`). A committed trusted removal remains cancellation evidence until every retained uninspected or withdrawn proposal is accounted for. Known targets can finish their own cancellation/fence independently, while exact finalization receipts prevent repeated finalization. Late registration and withdrawn cleanup both consume `outstandingIntents`; an already-committed removal is not rewritten.

Unrelated withdrawn cleanup runs under its own durable owner, outside another caller's recovery result. Explicit participants and actual shared removal dependencies still wait/report partial recovery. Fresh inspection schedules eligible replay even if local cleanup fails. Completing cleanup or registration coalesces one removal rescan, including a removal already attempted by the active drain. A gated regression witnesses rejection notification and queued cleanup completion before release; writer-barrier expiry fails the test rather than making it pass.

Live failed cross-authority proposals remain retryable without replacing the accepted source route prematurely. Withdrawn retirement is awaited outside authority lanes before a different authority is rejected; generations/cancellation are rechecked. Withdrawn cleanup, failed live registration and an unbound service needing a server now have distinct recovery guidance. Superseded and withdrawn owners cannot reactivate through retry.

Uncertainty short-circuits replay before per-intent failure accounting, and replay callers preserve the initiating write diagnostic identity. Cancelled reads retain uncertainty without recording cancellation as storage failure. The selected presentation policy clears settled write history after successful trusted writes/verified recovery; unresolved diagnostics retain priority. Discarded successor attempts no longer defeat the eight-entry history bound.

Confirmed but undelivered approval recovery closes only its exact live pairing session and keeps the saved credential. A separate local pair-again message survives settled trusted-history clearing; real TLS coverage verifies a new pairing and token delivery. Registration test observers share one noncancelling completion relay per ticket; timeouts and independently cancelled observations cannot cancel or overwrite the registration subscription. Teardown releases gates and drains owners with bounded backstops.

### Manual trusted-storage conflicts

Retry Recovery resolves an uncertain write only when storage matches its recorded predecessor or candidate. Fix unreadable storage access first. If bytes match neither state, preserve the trusted record and request journals for explicit manual repair; restore an exact recorded state only through authorized trusted-storage maintenance, then retry verification. Do not delete the record, adopt unfamiliar bytes automatically or treat relaunch as proof of cancellation/settlement. This change adds no adoption action or persisted handoff log.

### Acceptance results

- Full Swift core/packaging: **697 tests, six expected skips, zero failures**, including existing opted-in local Metal/GPU fixtures.
- Focused Release trusted/transport/packaging selection: **255 tests, zero failures**.
- Strict-executor repetitions: **20 × 59 Debug = 1,180**, **20 × 208 Release = 4,160**, all passing (**5,340 repeated executions**). Isolated TLS/transport: **3 × 39**, all passing.
- Headless actual Mac-model recovery checks passed under Python 3.9.6 and 3.15.0. Both unsigned Release app builds passed in `/tmp/HolodeckPR59Validation`; neither app was installed or launched.
- Existing rendering tests verified eight test scenes and 25 local authoring scenes at `8348af807717ea0e436208e957c333ec271e935380a9ea68b1db5aca56df13a5`. The packaged native tool reports checksum-verified checker 1.1.1/interface 1, source `58ed409e023b9b1ccbc08dcedd5b38c1090e14fc`, SHA-256 `8a8229c76e6e42d91d84fe9744bf53bbcda0c9dc8064ba82a41e2b15bb66ef19`.

Commands retain the prior full-suite invocation with `HOLODECK_AUTHORING_FIXTURE=/Volumes/Pro2T/HolodeckShaders HOLODECK_GPU_TESTS=1`, the Release filter `Trusted|ShaderLibraryToolTests|CatalogNetworkTests|LocalClientRecoveryTests`, and both interpreter invocations of `tools/check_mac_requests_recovery.py`. App builds use isolated DerivedData, `CODE_SIGNING_ALLOWED=NO`, macOS/tvOS destinations and the existing literal C++ SDK include setting.

### Paired Release measurements

Seven alternating samples compare frozen PR #58 products and final products on the same filesystem, Apple Swift 6.4.2/macOS 27.2 SDK, with identical standalone workloads. Injected trusted storage and temporary real metadata measure coordination rather than Keychain, Codex or GPU throughput. Medians are descriptive milliseconds; structural assertions impose no CI timing thresholds.

| Workload | PR #58 ms | Follow-up ms | Follow-up reads / writes / encodings |
|---|---:|---:|---:|
| 200 sequential revocations | 79.650 | 80.437 | 1 / 400 / 400 |
| 50 queued revocations | 117.927 | 118.844 | 2 / 100 / 100 |
| 100 queued revocations | 252.582 | 255.868 | 2 / 200 / 200 |
| 200 queued revocations | 575.524 | 567.927 | 2 / 400 / 400 |
| 100 intent-free recoveries | 46.668 | 47.326 | 100 / 0 / 0 |
| 100 late-recovery pairs | 278.828 | 272.528 | 200 / 100 / 100 |
| 200 same-authority registrations | 17.265 | 18.260 | 200 / 0 / 0 |
| 20 failed-cleanup/replacement/recovery cycles | 187.925 | 199.478 | 81 / 0 / 0 |
| 20 failed and withdrawn proposals | 137.906 | 142.046 | 40 / 0 / 0 |
| 50 commit-then-error revocations | 13.984 | 16.363 | 101 / 100 / 100 |

All listed read/write/encoding counts match the baseline. Normal revoke/removal retains two writes/encodings, without another backend read. Queued 50/100/200 workloads retain linear admission bookkeeping and zero final obligations. Cleanup profiles release obsolete entries, tasks and recovery pins; failed-write profiles retain one readback per admitted failed write and no final uncertainty. Cancelled-registration contention remains bounded to one raw read and zero encodings/writes/final subscribers.

### Evidence and limits

Local receipts: `/tmp/pr59-final-tests.json`, `/tmp/pr59-model-results.json`, `/tmp/pr59-app-results.json`, `/tmp/pr59-debug-races.json`, `/tmp/pr59-races.json`, `/tmp/pr59-tls-results.json`, `/tmp/pr59-profile-raw.json`, `/tmp/pr59-profile-summary.json`, `/tmp/pr59-extra-profile-raw.json`, `/tmp/pr59-extra-profile-summary.json`, `/tmp/pr59-artifact-info.json`, and source-hash inventories `/tmp/pr59-final-source.json` / `/tmp/pr59-app-source.json`. Original removal regressions failed before their fixes. Repetition exposed the missed rescan, then `/tmp/pr59-rescan-witness.log` reproduced it with both gates witnessed. Superseded/interrupted development acceptance results are retained separately in `/tmp/pr59-development` and are excluded from final totals.

Desktop UI runtime checks remain **blocked by instruction**. Physical Apple TV/tvOS simulator runtime, live Bonjour/LAN and real Codex publication were not run. Six expected skips cover two catalog profiles, directory reload profile, live Bonjour, real Codex publication and the opt-in worker idle-CPU profile. Separate unchanged Python worker/checker suites, external library compile-all and standalone GPU profiles were not rerun; Swift process/packaging, isolated TLS, headless Mac-model and existing local rendering fixtures did run. Linux CI, checker artifacts/locks, network messages, persisted formats and supervision policy are unchanged. No live installation, request enablement, merge or deployment was performed.


## PR #59 follow-up — exact cleanup ownership and dismissible outcomes (2026-11-24)

Validated against merged PR #59 (`273e734`, reviewed head `8e332f4`) on the same filesystem and compiler. No live installation, production request enabling, merge or deployment occurred.

Cleanup now keeps proposal and task identities separate, drains predecessors before successor admission, and checks slot ownership before reopening work or diagnostics. A pass reuses its admitted cleanup task across sweeps and rechecks participants/dependencies after inspection and sealing. The terminal participant check is performed under authority admission. Deterministic tests witness stale admission, predecessor completion, late withdrawal and once-per-pass recovery; the full production sequences alleged by the qualified review comments are not claimed as reproduced.

Verified cancellation/finalization leaves the unresolved-obligation set while removal inventory and exact receipts remain available to uninspected targets. Healthy targets may depart independently; late and withdrawn targets still consume retained cancellation evidence. Destination approvals continue under the accepted owner's permit while replacement preparation waits, followed by fresh evidence validation before activation. Registration recovery is requester-scoped, with a nonblocking exact proposal route for cross-authority failures and generation checks against delayed cleanup.

New recovery outcomes are session-local, device-scoped notices rather than checkout blockers or historical error strings. They survive server replacement until explicit dismissal or app exit. Seven exact notices plus one revisioned overflow summary bound retained presentation; stale dismissal cannot clear new notices or live uncertainty. The Mac settings expose Dismiss independently of transport status. Recovered approval closes only the matching TLS session and preserves saved credentials. Notices pin the authority without retaining idle request services. No persisted outcome log or format change was added.

### Final acceptance

- Full Swift core/packaging suite: **709 tests, 6 expected skips, zero failures**, including existing local native Metal/GPU fixtures and the opted-in authoring fixture.
- Release trusted/packaging/network selection: **267 tests, zero failures**.
- Optimized and Debug race repetition: **5,390 executions** across 20 Release and 10 Debug runs, zero failures, strict executor and bounded subprocess-group cleanup.
- Supplementary default-executor focused selection: **84 tests, zero failures**.
- Three separate TLS/network/client recovery selections passed; recovered pairing, genuine revocation and token retention are covered.
- Actual headless Mac request-model checks passed with Python 3.9 and the current supported local interpreter.
- Unsigned Release Mac and tvOS app builds passed in `/tmp/HolodeckPR60Validation`; neither app was installed or launched.
- Final receipts verify **100 source hashes**. Superseded development runs, including obsolete test wording/registration expectations and a slow background-clock run, are excluded from acceptance.

### Paired Release profiling

Five alternating samples per version, with the same compiler/filesystem and identical standalone workloads. Injected trusted stores and isolated request directories are used; these timings do not measure production Keychain latency. Times are descriptive medians; CI uses structural assertions, not timing thresholds.

| Workload | PR #59 median ms | Follow-up median ms | Follow-up reads / writes / encodings |
| --- | ---: | ---: | --- |
| 200 sequential revocations | 78.234 | 78.478 | 1 / 400 / 400 |
| 50 queued revocations | 119.797 | 119.319 | 2 / 100 / 100 |
| 100 queued revocations | 252.286 | 256.530 | 2 / 200 / 200 |
| 200 queued revocations | 577.230 | 579.841 | 2 / 400 / 400 |
| 100 intent-free recoveries | 46.421 | 46.712 | 100 / 0 / 0 |
| 100 late recovery pairs | 275.249 | 275.955 | 200 / 100 / 100 |
| 200 same-authority registrations | 17.958 | 21.718 | 200 / 0 / 0 |
| 20 failed/withdrawn proposals | 137.833 | 139.615 | 40 / 0 / 0 |
| 50 commit-then-error revocations | 12.387 | 12.449 | 101 / 100 / 100 |

All listed workload read/write/encoding counts match PR #59. Normal revoke/removal retains two trusted writes and encodings. Notice dismissal performs no trusted write or encoding; overflow remains bounded and notice retention does not pin a service. Queued profiles retain linear admission bookkeeping. Cleanup/task completion and stale callbacks are tested with witnessed gates and bounded backstops. Additional per-registration observation work is included in the measurements rather than described as a speedup.

### Limits

Desktop UI runtime checks remain **blocked by the standing instruction**. Physical Apple TV/simulator runtime, live Bonjour/LAN, and real Codex publication were not run. The existing six opt-in/environment skips remain explicit in the suite log. Separate unchanged Python worker/checker suites, external shader-library compile-all and standalone GPU profiles were not rerun; the existing Swift/native/GPU fixtures did run. Linux CI, checker artifacts/locks, worker/checker/shader code, network messages and persisted formats remain unchanged.

## PR #60 follow-up — exact registration retries and independent replay (2026-11-25)

- Failed proposals now own an invalidatable registration identity. Request recovery makes one attempt per authority and exact candidate. The bound service retains its ordinary retry action, while an unbound catalog server has an explicit Retry Registration action.
- Failed departure dependencies carry their source ticket. Recovery shares that endpoint and resumes only the eligible dependent proposal. Exceptional departure coverage uses explicit fixture injection.
- Sealed recovery continues independent cancellation after a target interruption. A refreshed receipt requires the exact predecessor and accepted installation. Withdrawn cleanup remains tracked through diagnostic publication. An independently settled target does not report a recovery failure merely because its old receipt can no longer authorize replay.
- Settings keep inspection tickets and dismissal errors separate, with stable recovery rows and singular notice wording.

Validation on macOS, from the Swift source inventory in `/tmp/pr61-stable-source.json`:

- **721 core tests accounted for** across bounded selections, with **715 passing and 6 expected skips**. The usual executor runs stalled in unchanged clock tests. Local fallback runs used the dependency's `TASK_MEGA_YIELD_COUNT` setting. An unchanged client backoff test timed out in separate selections and passed in the bounded core run. All tests in the inventory have a passing or expected-skip result on the frozen sources.
- **248 Release tests** passed. The 16 focused boundary tests passed eight Debug and fifteen Release repetitions, **368** executions with no failures. The focused compatibility and outcome selection passed **72** tests.
- The isolated TLS/network selection passed **39** tests. The client backoff case passed in the bounded core run. Headless MacRequestsModel checks passed with Python 3.9 and the current local interpreter. The headless dismissal probe used the actual MacLibraryModel logic with an injected isolated server.
- The **14** native packaging, compiler and GPU checks passed. Core coverage included the local authoring fixture. Both unsigned Release apps built and the tvOS product includes the merged privacy manifest. The packaged Mac checker reported version **1.1.1**, interface **1**, and the pinned artifact SHA-256.
- Desktop UI runtime remains blocked by instruction. Physical-device and simulator runtime, live Bonjour/LAN, real Codex publication, and standalone unchanged worker/checker/shader suites were outside this validation.

Five paired Release samples per build used the same compiler and filesystem. Each sample injected 50 failed same-authority registrations, each followed by one Retry Recovery click while the backend still rejected reads.

| Work per sample | Merged PR #60 | Follow-up |
| --- | ---: | ---: |
| Registration admissions | 150 | 100 |
| Trusted reads | 250 | 150 |
| Trusted writes / encodings | 0 / 0 | 0 / 0 |
| Descriptive median | 67.3 ms | 55.2 ms |

Structural checks enforce the attempt and read counts. The timings do not set a threshold. Receipts are in `/tmp/pr61-stable-core-coverage.json`, `/tmp/pr61-stable-release-results.json`, `/tmp/pr61-stable-debug-results.json`, `/tmp/pr61-stable-apps-results.json`, `/tmp/pr61-stable-races-*-results.json`, `/tmp/pr61-stable-profile-results.json`, and `/tmp/pr61-stable-packaged-tool.log`. The successful packaged command used `library artifact-info --json`.

## PR #62 follow-up — issuer-owned departure recovery and registration outcomes (2026-11-25)

- A retained departure has one endpoint owned by its issuing authority. Foreign recipients observe settling and retirement through that authority. A late attachment cannot restore a retired endpoint.
- Retry Recovery reports exact attempted tickets even on early exit and independently tries any remaining dependency that its registration pass skipped. A known conflicting preparation prevents new registration admission while leaving departure repair available.
- A standalone retry skipped before submission leaves Start available and shows a non-error status. Replay failure after an accepted retry stays visible for the accepted binding. Exceptional departures in the regressions are explicitly injected.

Validation on macOS and Apple silicon, using an isolated worktree and build cache:

- **729 core tests** accounted for in bounded batches, with **723 passing and six expected skips**. The local batches use `TASK_MEGA_YIELD_COUNT=0` for the test clock. A 105-test focused Debug selection and a **256**-test Release selection also passed.
- Eight boundary tests passed ten Debug and fifteen Release repetitions, **200 executions**. The isolated TLS/network selection passed **39** tests. Headless Mac model checks passed with Python 3.9 and the current local interpreter.
- The **14** native packing, compiler and GPU tests passed. Core coverage includes the local authoring fixture. Both unsigned Release apps built. The tvOS app includes its privacy manifest, and the packaged Mac checker reports version **1.1.1**, interface **1**, and its pinned SHA-256.
- Desktop UI runtime remains blocked by instruction. Physical-device and simulator runtime, live LAN, real Codex publication, and the separate unchanged worker, checker, and shader suites were outside this run.

Five paired optimized samples per build used the same compiler and filesystem. Each sample ran 25 conflict-blocked retry scenarios and 25 defensive missing-original scenarios. The endpoint count measures distinct handles returned by three failed proposals per missing-original ticket.

| Work per sample | Merged PR #62 | Follow-up |
| --- | ---: | ---: |
| Registration admissions in conflict scenarios | 75 | 50 |
| Trusted reads in conflict scenarios | 50 | 50 |
| Trusted writes / encodings in conflict scenarios | 0 / 0 | 0 / 0 |
| Distinct handles issued for 25 missing-original tickets | 75 | 25 |
| Descriptive median | 1245.1 ms | 995.0 ms |

The comparison checks structural counts without a timing threshold. Local receipts are in `/tmp/pr63-source.json`, `/tmp/pr63-core-coverage.json`, `/tmp/pr63-release-results.json`, `/tmp/pr63-debug-results.json`, `/tmp/pr63-races-*-results.json`, `/tmp/pr63-apps-results.json`, and `/tmp/pr63-profile-results.json`.

## PR #63 follow-up — standalone retry and aborted recovery reporting (2026-11-26)

- A standalone retry whose proposal changes during repair now reports the original repair failure in Settings and leaves Start available.
- An aborted trusted pass prioritizes its stopping error in the bounded report, retains attempted departure keys, and counts a still-current requester receipt when its own pass stopped before evaluating it. Independent routes and stale receipts cannot reverse an authoritative exclusion.
- Regression coverage exercises injected departure recovery, full diagnostic capacity, genuine supersession, stale receipts, and continued retry eligibility.

Validation ran on macOS and Apple silicon. The final builds used isolated caches on the external validation volume. Validation used merged PR #63 as the baseline. PR #64 advanced main with disjoint Python worker changes during this run.

- The bounded Swift core inventory recorded **727 passes and six expected skips** across configurations. The focused Debug and Release runs each passed **100** tests. The separate Debug run of `testLatestAdmittedRegistrationWinsAndCancelledNewestDoesNotReviveOlder` timed out at the backstop. Its Release run passed and accounts for the case in the inventory. The Debug timeout remains open.
- Nine boundary cases passed ten Debug repetitions and 10 Release repetitions, **180 executions**. The optimized recovery smoke probe passed **30** checks. The separate TLS/network and local native packaging, Metal compiler and GPU selections passed **39** and **14** tests respectively.
- Both unsigned Release apps built. The tvOS app contains its privacy manifest, and the bundled Mac checker reports version **1.1.1**, interface **1**, and the pinned SHA-256.
- Desktop UI runtime remains blocked by instruction. Physical-device and simulator runtime, live LAN, real Codex publication, and standalone suites for the unchanged Python worker, checker, and shaders were outside this run.

The local receipts for this Swift follow-up use the working prefix `/tmp/pr64-final-`; PR #64 itself contained the Python worker changes. The Debug and Release logs for the timed-out case end in `final-default-latest-registration.log` and `optimized-latest-registration.log`, respectively.
