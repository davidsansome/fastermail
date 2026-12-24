# Testing, Simulator Workflow & Deployment Guide

This guide documents how to run every test suite, test UI changes with `FakeJMAPServer` on isolated iOS Simulators, deploy to a physical iPhone, and avoid known environment pitfalls.

---

## 1. Running All Test Suites

All 9 test suites must pass before committing non-trivial changes:

### A. Local Swift Packages (macOS — Fast, ~0.4s each)
```bash
for pkg in DesignSystem MIMEParser HTMLRendering JMAPClient Storage SyncEngine; do
  echo "=== Testing $pkg ==="
  (cd "Packages/$pkg" && swift test)
done
```
Current package suites include:
- `DesignSystem`: semantic tokens, deterministic label/avatar colors
- `MIMEParser`: RFC 5322/2047 headers, charsets, multipart, security headers, adversarial/fuzz tests
- `HTMLRendering` (**54 tests**): `HTMLSanitizer`, `TrackerStripper`, `ImageProxyRewriter`, `DarkModeStyler`, `ContentRuleListBuilder`, `WebViewPool`, `CIDSchemeHandler`, `DKIMUnsubscribeValidator`, `MarkdownToEmailHTML`, `HTMLRenderingPipeline`, and `QuotedTextCollapser` (18 tests including 50k nested-div DoS guard)
- `JMAPClient` (**27 tests**): session/redirect auth preservation, batched RPC, errors/patches, models, blobs, SSE
- `Storage` (**23 tests**): App Group WAL, migrations v1→v2, FTS5 `rowid` stability, thread summary projection, disk cache, Keychain
- `SyncEngine` (**30 tests**): bootstrap, delta sync, `MutationOutbox` commit-then-drop reconciliation, compose/drafts, hybrid search, NSE helper, FakeJMAPServer integration

A test that opens an extension database (`AppGroupDatabase.openForExtension`, `NSESyncHelper`) passes a `NotificationCenter` of its own (to `openForExtension` in an `ExtensionOwner`). On the default one, ending the access suspends every database that other tests running in the same process opened for the extension.

After a change to what goes on top of synced data (`rebasePendingMutations`, `pruneCaughtUpAckedMutations`), run many random histories once: `REBASE_SEEDS=200 swift test --filter PendingRebaseTests` in `Packages/SyncEngine` takes about two minutes, and `REBASE_FROM=200 REBASE_SEEDS=400` runs the next 200. More at once make requests time out.

### B. Fake JMAP Server Tests (Node 22+, zero npm deps)
```bash
node --experimental-strip-types --test Tools/FakeJMAPServer/test/*.test.ts
```

### C. Cloudflare Worker Tests (Vitest)
```bash
cd cloud/fastermail-worker
npm run typecheck
npm test
```

### D. iOS App & NSE Tests (`FastermailTests` — 19 tests)
Always run against a **dedicated ephemeral iOS 26.5 Simulator** with automatic cleanup (`trap`):

```bash
set -e
SIM_UDID=$(xcrun simctl create "Fastermail-tests" \
  "com.apple.CoreSimulator.SimDeviceType.iPhone-Air" \
  "com.apple.CoreSimulator.SimRuntime.iOS-26-5")
cleanup() {
  xcrun simctl shutdown "$SIM_UDID" >/dev/null 2>&1 || true
  xcrun simctl delete "$SIM_UDID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

xcodebuild test \
  -project Fastermail.xcodeproj \
  -scheme Fastermail \
  -destination "platform=iOS Simulator,id=$SIM_UDID"
```

---

## 2. Live UI Verification in an Ephemeral iOS Simulator

For any UI or runtime behavior change, visually verify the feature in an isolated iOS 26.5 Simulator against `FakeJMAPServer`, inspect screenshots, and **always shut down and delete the simulator afterward**.

### Step 1: Start `FakeJMAPServer` on an Ephemeral Port
```bash
cd Tools/FakeJMAPServer
node --experimental-strip-types src/cli.ts --port 0
# Prints: LISTENING_URL=http://127.0.0.1:<PORT>
```
- **Default seeded account:** `accountId: "acc-1"`, Bearer token: `"fake-dev-token"`, session URL: `http://127.0.0.1:<PORT>/.well-known/jmap`
- **Important `Email/set` detail:** When injecting HTML emails into `FakeJMAPServer` via `POST /jmap`, pass `"htmlBody": [{ "partId": "p1", "type": "text/html" }]` and `"textBody": [{ "partId": "p2", "type": "text/plain" }]` alongside `"bodyValues"` (not `bodyStructure`).
- **Control hooks:** `POST /__test/accounts` (parallel isolation), `POST /__test/deliver`, `POST /__test/identities` (add, change or delete sending addresses), `POST /__test/advanceTime`, `POST /__test/config` (latency, `commitThenDrop`, `mailboxMode`, `failNextStatus`), `POST /__test/reset`, `GET /__test/state` (assert zero tracker hits, inspect push/unsub deliveries).

### Step 2: Boot Ephemeral Simulator, Install & Launch with Debug Flags
```bash
SIM_UDID=$(xcrun simctl create "Fastermail-ui" \
  "com.apple.CoreSimulator.SimDeviceType.iPhone-Air" \
  "com.apple.CoreSimulator.SimRuntime.iOS-26-5")
xcrun simctl boot "$SIM_UDID"
xcrun simctl bootstatus "$SIM_UDID" -b

xcodebuild build \
  -project Fastermail.xcodeproj \
  -scheme Fastermail \
  -destination "platform=iOS Simulator,id=$SIM_UDID" \
  -derivedDataPath /tmp/FastermailSimDD

xcrun simctl install "$SIM_UDID" \
  /tmp/FastermailSimDD/Build/Products/Debug-iphonesimulator/Fastermail.app

xcrun simctl launch "$SIM_UDID" com.davidsansome.fastermail \
  -jmapSessionURL "http://127.0.0.1:<PORT>/.well-known/jmap" \
  -apiToken "fake-dev-token" \
  -resetLocalCache true \
  -disableAnimations true
```

### Step 3: Interact & Capture Screenshots (`MobileBuildMCP`)
- Bind `MobileBuildMCP` to a per-session profile pointing at `SIM_UDID` and `bundleId: "com.davidsansome.fastermail"`.
- Use `snapshot_ui` to inspect accessibility identifiers (`threadList.row.<threadId>`, `threadDetail.quotedTextToggle.<emailId>`, `threadDetail.action.archive`, etc.), `touch` (`down: true, up: true, delay: 0.1`) to reliably activate buttons/rows, and `screenshot({ returnFormat: "path" })` to visually verify layout.

### Step 4: Mandatory Cleanup
Always clean up the simulator and stop `FakeJMAPServer` before finishing:
```bash
xcrun simctl shutdown "$SIM_UDID" 2>/dev/null || true
xcrun simctl delete "$SIM_UDID" 2>/dev/null || true
xcrun simctl list devices | grep -i "Fastermail-" || echo "Clean: zero Fastermail simulators"
```

---

## 3. Building & Installing on a Physical iPhone

```bash
DEVICE_ID="<IPHONE_UDID>" # discover via: xcrun devicectl list devices

xcodebuild build \
  -project Fastermail.xcodeproj \
  -scheme Fastermail \
  -configuration Release \
  -destination "platform=iOS,id=$DEVICE_ID" \
  -allowProvisioningUpdates

xcrun devicectl device install app \
  --device "$DEVICE_ID" \
  "<DERIVED_DATA>/Build/Products/Release-iphoneos/Fastermail.app"

xcrun devicectl device process launch \
  --device "$DEVICE_ID" \
  com.davidsansome.fastermail
```

Install **Release** for everyday use: Debug builds are unoptimised, so opening an email takes noticeably longer. To profile with the `[ThreadPerf]` logs, which Release omits, build with `-configuration Debug` and install from `Debug-iphoneos` instead.

---

## 4. Known Environment & Toolchain Gotchas

1. **Never use `simctl clone` on a booted simulator:** Always use `xcrun simctl create` with an explicit iOS 26 runtime (`com.apple.CoreSimulator.SimRuntime.iOS-26-5`) because Fastermail's deployment target is iOS 26.0.
2. **Wrangler v4 needs Node v26+:** The default shell Node (`v23.7.0`) works great for `FakeJMAPServer`, but `cloud/fastermail-worker` requires Node `v26.15.0+` (`PATH="$HOME/.nvm/versions/node/v26.15.0/bin:$PATH"`) for `wrangler@4` (`createZstdDecompress`).
3. **Regenerating `Fastermail.xcodeproj`:** Only needed when changing `project.yml` (or adding new files under `App/Extensions/NotificationService/`). Run `xcodegen generate` in the repository root and verify `NotificationService.swift` stays excluded from the `Fastermail` app target.
4. **Never commit real account data or tokens:** Keep any real-account evaluation scripts/corpora strictly outside the repository (e.g. in an agent scratch folder) and delete them after validation.
