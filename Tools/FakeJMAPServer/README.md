# Fastermail Fake JMAP Server

Standalone, zero-runtime-dependency Node 22+ TypeScript Fake JMAP Server (`node --experimental-strip-types`, tested on Node `23.7.0`) for Fastermail unit, integration, and iOS Simulator end-to-end tests.

## Quick Start

```bash
# Fixed port
node --experimental-strip-types Tools/FakeJMAPServer/src/cli.ts --port 8080

# Ephemeral port (parallel swarm safe — prints LISTENING_URL=http://127.0.0.1:<port>)
node --experimental-strip-types Tools/FakeJMAPServer/src/cli.ts --port 0
```

## Running Tests

```bash
node --experimental-strip-types --test Tools/FakeJMAPServer/test/*.test.ts
```

Regenerating deterministic binary fixtures in `fixtures/`:

```bash
node --experimental-strip-types Tools/FakeJMAPServer/src/generate-fixtures.ts
```

## Default Seeded Account & Parallel Isolation

- **Default account:** `accountId: "acc-1"`, Bearer token: `"fake-dev-token"`
- **Dynamic isolated accounts:** `POST /__test/accounts` -> `201 { accountId, token, sessionUrl }`
  - Each account has completely isolated mailboxes, emails, threads, submissions, blobs, push subscriptions, SSE subscribers, fake clock, and fault injection settings.

## Endpoints

| Endpoint | Description |
| --- | --- |
| `GET /.well-known/jmap` | JMAP Session (Core, Mail, Submission with `FUTURERELEASE` `for`/`until`, Contacts) |
| `POST /jmap` | Batched JMAP RPC (`#resultReference`, `#creationId`, limit enforcement, RFC 8620/8621/9610 methods) |
| `POST /upload/:accountId` | Binary blob upload |
| `GET /download/:accountId/:blobId/:name` | Blob download with MIME types, `Content-Length`, and HTTP `Range` (`206`/`416`) |
| `GET /events` | SSE `text/event-stream` emitting JMAP `StateChange` events |
| `GET /img?did=&u=&exp=&sig=` | Local Safe Image Proxy matching Cloudflare Worker HMAC (`v1\|u\|exp`, canonical base64url + hex fallback) |
| `POST /unsub` | Local One-Click Unsubscribe Proxy (`v1\|unsub\|u\|exp`, sends `List-Unsubscribe=One-Click`) |
| `GET /static/:name` | Local safe fixture assets (`safe-banner.png`, `sample-photo.png`, `inline-logo.png`, `pixel.png`) |
| `GET /track/*` | Local tracker pixel endpoints (recorded in `/__test/state` so tests can assert 0 tracker hits) |

## Test Control Hooks

All `/__test/*` endpoints select an account via `Authorization: Bearer <token>`, `?accountId=<id>`, or JSON body `accountId` (defaulting to `acc-1`):

- `POST /__test/accounts` — create isolated account (`{ accountId?, token? }`)
- `POST /__test/deliver` — inject new email into Inbox/specified mailbox, advance states, emit SSE `StateChange`, fire `EmailDelivery` push webhooks
- `POST /__test/identities` — `{ "put": [{ "id", "email", ... }], "destroy": ["id-work"], "silent": true }` adds, changes and deletes identities as another client would; `silent` sends no `StateChange`
- `POST /__test/advanceTime` — `{ "seconds": 60 }` advances fake clock, finalizes due `HOLDFOR`/`HOLDUNTIL` submissions, expires due `PushSubscription`s
- `POST /__test/config` — configure `latencyMs`, `mailboxMode` (`"labels"` | `"folders"`), `failNextStatus`, `failNextRetryAfter`, `commitThenDrop`, `cannotCalculateChangesTypes`, `maxObjectsInGet`, `maxCallsInRequest`, `maxSizeRequest`, `enableContacts`, `deviceMasterSecret`, `deviceKeys`
- `POST /__test/reset` — reset account state, clock, config, and logs to deterministic seed
- `GET /__test/state` — inspect current state tokens, clock, config, recorded pushes, tracker hits, and unsubscribe hits
