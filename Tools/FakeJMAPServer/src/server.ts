import { randomUUID } from "node:crypto";
import { createServer } from "node:http";
import type { IncomingMessage, Server, ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { loadOrGenerateFixtures } from "./fixtures.ts";
import { executeJMAPRequest } from "./jmap.ts";
import { handleImageProxy, handleUnsubProxy } from "./proxy.ts";
import { ALL_DATA_TYPES, ServerRegistry } from "./store.ts";
import type { AccountStore } from "./store.ts";
import {
  JMAP_CONTACTS_CAPABILITY,
  JMAP_CORE_CAPABILITY,
  JMAP_MAIL_CAPABILITY,
  JMAP_SUBMISSION_CAPABILITY,
} from "./types.ts";
import type { JMAPRequest } from "./types.ts";

export interface FakeJMAPServerHandle {
  server: Server;
  registry: ServerRegistry;
  url: string;
  port: number;
  host: string;
  close(): Promise<void>;
}

function extractBearerToken(req: IncomingMessage): string | null {
  const auth = req.headers.authorization;
  if (!auth) return null;
  const match = /^Bearer\s+(.+)$/i.exec(auth.trim());
  return match ? match[1].trim() : null;
}

function readRequestBody(req: IncomingMessage, maxBytes?: number): Promise<Buffer> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let total = 0;
    let aborted = false;

    req.on("data", (chunk: Buffer) => {
      if (aborted) return;
      total += chunk.length;
      if (maxBytes !== undefined && total > maxBytes) {
        aborted = true;
        reject(new Error("BODY_TOO_LARGE"));
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      if (!aborted) resolve(Buffer.concat(chunks));
    });
    req.on("error", (err) => {
      if (!aborted) reject(err);
    });
  });
}

function sendJson(
  res: ServerResponse,
  status: number,
  body: unknown,
  extraHeaders?: Record<string, string | number>,
): void {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(payload),
    ...(extraHeaders ?? {}),
  });
  res.end(payload);
}

function sendProblemJson(
  res: ServerResponse,
  status: number,
  type: string,
  detail: string,
  extraHeaders?: Record<string, string | number>,
  extraFields?: Record<string, unknown>,
): void {
  const payload = JSON.stringify({ type, status, detail, ...(extraFields ?? {}) });
  res.writeHead(status, {
    "Content-Type": "application/problem+json; charset=utf-8",
    "Content-Length": Buffer.byteLength(payload),
    ...(extraHeaders ?? {}),
  });
  res.end(payload);
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function buildSessionDocument(store: AccountStore, baseUrl: string): Record<string, unknown> {
  const cfg = store.config;
  const mailCap = {
    maxMailboxesPerEmail: cfg.mailboxMode === "folders" ? 1 : null,
    maxMailboxDepth: null,
    maxSizeMailboxName: 255,
    maxSizeAttachmentsPerEmail: 50_000_000,
    emailQuerySortOptions: ["receivedAt", "sentAt", "size", "from", "to", "subject"],
    mayCreateTopLevelMailbox: true,
  };
  const submissionCap = {
    maxDelayedSend: cfg.maxDelayedSend,
    submissionExtensions: {
      FUTURERELEASE: ["for", "until"],
    },
  };

  const capabilities: Record<string, unknown> = {
    [JMAP_CORE_CAPABILITY]: {
      maxSizeUpload: 50_000_000,
      maxConcurrentUpload: 4,
      maxSizeRequest: cfg.maxSizeRequest,
      maxConcurrentRequests: 4,
      maxCallsInRequest: cfg.maxCallsInRequest,
      maxObjectsInGet: cfg.maxObjectsInGet,
      maxObjectsInSet: 500,
      collationAlgorithms: ["i;ascii-casemap", "i;unicode-casemap"],
    },
    [JMAP_MAIL_CAPABILITY]: mailCap,
    [JMAP_SUBMISSION_CAPABILITY]: submissionCap,
  };

  const accountCapabilities: Record<string, unknown> = {
    [JMAP_CORE_CAPABILITY]: {},
    [JMAP_MAIL_CAPABILITY]: mailCap,
    [JMAP_SUBMISSION_CAPABILITY]: submissionCap,
  };

  const primaryAccounts: Record<string, string> = {
    [JMAP_CORE_CAPABILITY]: store.accountId,
    [JMAP_MAIL_CAPABILITY]: store.accountId,
    [JMAP_SUBMISSION_CAPABILITY]: store.accountId,
  };

  if (cfg.enableContacts) {
    capabilities[JMAP_CONTACTS_CAPABILITY] = {};
    accountCapabilities[JMAP_CONTACTS_CAPABILITY] = {};
    primaryAccounts[JMAP_CONTACTS_CAPABILITY] = store.accountId;
  }

  return {
    capabilities,
    accounts: {
      [store.accountId]: {
        name: "david@fastermail.test",
        isPersonal: true,
        isReadOnly: false,
        accountCapabilities,
      },
    },
    primaryAccounts,
    username: "david@fastermail.test",
    apiUrl: `${baseUrl}/jmap`,
    downloadUrl: `${baseUrl}/download/{accountId}/{blobId}/{name}?type={type}`,
    uploadUrl: `${baseUrl}/upload/{accountId}`,
    eventSourceUrl: `${baseUrl}/events?types={types}&closeafter={closeafter}&ping={ping}`,
    state: `s-${store.sessionStateCounter}`,
  };
}

function resolveTestAccount(
  req: IncomingMessage,
  url: URL,
  registry: ServerRegistry,
  bodyAccountId?: string,
): AccountStore | null {
  const token = extractBearerToken(req);
  if (token) {
    return registry.getByToken(token);
  }
  const queryAcc = url.searchParams.get("accountId");
  if (queryAcc) {
    return registry.getById(queryAcc);
  }
  if (bodyAccountId) {
    return registry.getById(bodyAccountId);
  }
  return registry.getDefaultAccount();
}

function snapshotStates(store: AccountStore): Record<string, string> {
  const out: Record<string, string> = {};
  for (const t of ALL_DATA_TYPES) {
    out[t] = store.stateToken(t);
  }
  return out;
}

export async function startFakeJMAPServer(options?: {
  host?: string;
  port?: number;
}): Promise<FakeJMAPServerHandle> {
  const host = options?.host ?? "127.0.0.1";
  const requestedPort = options?.port ?? 0;
  const fixtures = loadOrGenerateFixtures();
  const registry = new ServerRegistry(`http://${host}:${requestedPort}`, fixtures);

  const server = createServer((req, res) => {
    void handleRequest(req, res, registry).catch((err) => {
      if (!res.headersSent && !res.destroyed) {
        sendJson(res, 500, {
          error: "Internal Server Error",
          detail: err instanceof Error ? err.message : String(err),
        });
      }
    });
  });

  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(requestedPort, host, () => {
      server.off("error", reject);
      resolve();
    });
  });

  const addr = server.address() as AddressInfo;
  const actualUrl = `http://${host}:${addr.port}`;
  registry.setBaseUrl(actualUrl);

  return {
    server,
    registry,
    url: actualUrl,
    port: addr.port,
    host,
    close(): Promise<void> {
      registry.closeAll();
      return new Promise((resolve, reject) => {
        server.close((err) => (err ? reject(err) : resolve()));
      });
    },
  };
}

async function handleRequest(
  req: IncomingMessage,
  res: ServerResponse,
  registry: ServerRegistry,
): Promise<void> {
  const baseUrl = registry.getBaseUrl();
  const url = new URL(req.url ?? "/", baseUrl);
  const path = url.pathname;

  // --- Health / discovery ---
  if (path === "/health" && req.method === "GET") {
    sendJson(res, 200, { status: "ok", url: baseUrl });
    return;
  }

  // --- Test control: POST /__test/accounts (create isolated account) ---
  if (path === "/__test/accounts" && req.method === "POST") {
    const raw = await readRequestBody(req);
    let body: Record<string, unknown> = {};
    if (raw.length > 0) {
      try {
        body = JSON.parse(raw.toString("utf8")) as Record<string, unknown>;
      } catch {
        sendJson(res, 400, { error: "Invalid JSON body" });
        return;
      }
    }
    try {
      const store = registry.createAccount({
        accountId: typeof body.accountId === "string" ? body.accountId : undefined,
        token: typeof body.token === "string" ? body.token : undefined,
      });
      sendJson(res, 201, {
        accountId: store.accountId,
        token: store.token,
        sessionUrl: `${baseUrl}/.well-known/jmap`,
      });
    } catch (err) {
      sendJson(res, 409, { error: err instanceof Error ? err.message : String(err) });
    }
    return;
  }

  // --- Test control hooks (per-account via Bearer token or query/body accountId) ---
  if (path.startsWith("/__test/")) {
    const raw = req.method === "POST" ? await readRequestBody(req) : Buffer.alloc(0);
    let body: Record<string, unknown> = {};
    if (raw.length > 0) {
      try {
        body = JSON.parse(raw.toString("utf8")) as Record<string, unknown>;
      } catch {
        sendJson(res, 400, { error: "Invalid JSON body" });
        return;
      }
    }

    const store = resolveTestAccount(
      req,
      url,
      registry,
      typeof body.accountId === "string" ? body.accountId : undefined,
    );
    if (!store) {
      sendJson(res, 404, { error: "Account not found" });
      return;
    }

    if (path === "/__test/deliver" && req.method === "POST") {
      const email = store.deliverEmail({
        subject: typeof body.subject === "string" ? body.subject : undefined,
        from: body.from as never,
        to: body.to as never,
        textBody: typeof body.textBody === "string" ? body.textBody : undefined,
        htmlBody: typeof body.htmlBody === "string" ? body.htmlBody : undefined,
        mailboxId: typeof body.mailboxId === "string" ? body.mailboxId : undefined,
        mailboxIds: body.mailboxIds as Record<string, boolean> | undefined,
        threadId: typeof body.threadId === "string" ? body.threadId : undefined,
        keywords: body.keywords as Record<string, boolean> | undefined,
        receivedAt: typeof body.receivedAt === "string" ? body.receivedAt : undefined,
        extraHeaders: body.extraHeaders as Array<{ name: string; value: string }> | undefined,
        attachments: body.attachments as Array<{ fixtureKey: string; name?: string }> | undefined,
      });
      sendJson(res, 201, {
        accountId: store.accountId,
        emailId: email.id,
        threadId: email.threadId,
        states: snapshotStates(store),
      });
      return;
    }

    if (path === "/__test/identities" && req.method === "POST") {
      store.changeIdentities({
        put: Array.isArray(body.put) ? (body.put as never) : [],
        destroy: Array.isArray(body.destroy) ? body.destroy.map(String) : [],
        silent: body.silent === true,
      });
      sendJson(res, 200, {
        accountId: store.accountId,
        identities: [...store.identities.values()],
        states: snapshotStates(store),
      });
      return;
    }

    if (path === "/__test/advanceTime" && req.method === "POST") {
      const seconds = typeof body.seconds === "number" ? body.seconds : 0;
      const resData = store.advanceTime(seconds);
      sendJson(res, 200, {
        accountId: store.accountId,
        ...resData,
        states: snapshotStates(store),
      });
      return;
    }

    if (path === "/__test/config" && req.method === "POST") {
      if (typeof body.latencyMs === "number") store.config.latencyMs = Math.max(0, body.latencyMs);
      if (body.mailboxMode === "labels" || body.mailboxMode === "folders") {
        store.config.mailboxMode = body.mailboxMode;
        store.sessionStateCounter++;
      }
      if ("failNextStatus" in body) {
        store.config.failNextStatus =
          typeof body.failNextStatus === "number" ? body.failNextStatus : null;
      }
      if ("failNextRetryAfter" in body) {
        store.config.failNextRetryAfter =
          typeof body.failNextRetryAfter === "number" ? body.failNextRetryAfter : null;
      }
      if (typeof body.commitThenDrop === "boolean") {
        store.config.commitThenDrop = body.commitThenDrop;
      }
      if (Array.isArray(body.cannotCalculateChangesTypes)) {
        store.config.cannotCalculateChangesTypes = body.cannotCalculateChangesTypes.map(String);
      }
      if (typeof body.maxObjectsInGet === "number") {
        store.config.maxObjectsInGet = body.maxObjectsInGet;
        store.sessionStateCounter++;
      }
      if (typeof body.maxCallsInRequest === "number") {
        store.config.maxCallsInRequest = body.maxCallsInRequest;
        store.sessionStateCounter++;
      }
      if (typeof body.maxSizeRequest === "number") {
        store.config.maxSizeRequest = body.maxSizeRequest;
        store.sessionStateCounter++;
      }
      if (typeof body.maxDelayedSend === "number") {
        store.config.maxDelayedSend = body.maxDelayedSend;
        store.sessionStateCounter++;
      }
      if (typeof body.enableContacts === "boolean") {
        store.config.enableContacts = body.enableContacts;
        store.sessionStateCounter++;
      }
      if (typeof body.deviceMasterSecret === "string") {
        store.config.deviceMasterSecret = body.deviceMasterSecret;
      }
      if (body.deviceKeys && typeof body.deviceKeys === "object") {
        store.config.deviceKeys = {
          ...store.config.deviceKeys,
          ...(body.deviceKeys as Record<string, string>),
        };
      }
      if (typeof body.proxyUseFakeClock === "boolean") {
        store.config.proxyUseFakeClock = body.proxyUseFakeClock;
      }
      sendJson(res, 200, { accountId: store.accountId, config: store.config });
      return;
    }

    if (path === "/__test/reset" && req.method === "POST") {
      store.reset();
      sendJson(res, 200, {
        ok: true,
        accountId: store.accountId,
        now: store.nowIso(),
        states: snapshotStates(store),
      });
      return;
    }

    if (path === "/__test/state" && req.method === "GET") {
      sendJson(res, 200, {
        accountId: store.accountId,
        now: store.nowIso(),
        states: snapshotStates(store),
        config: store.config,
        recordedPushes: store.recordedPushes,
        recordedTrackerHits: store.recordedTrackerHits,
        recordedUnsubHits: store.recordedUnsubHits,
      });
      return;
    }

    sendJson(res, 404, { error: `Unknown test endpoint: ${path}` });
    return;
  }

  // --- Static fixtures, tracker pixels, unsubscribe target, and local proxy (/img, /unsub) ---
  if (path.startsWith("/static/") && req.method === "GET") {
    const assetName = decodeURIComponent(path.slice("/static/".length));
    const asset = registry.getFixtures()[assetName];
    if (!asset) {
      sendJson(res, 404, { error: "Static asset not found" });
      return;
    }
    res.writeHead(200, {
      "Content-Type": asset.mimeType,
      "Content-Length": asset.data.length,
      "Cache-Control": "public, max-age=3600",
    });
    res.end(asset.data);
    return;
  }

  if (
    (path.startsWith("/track/") || path.startsWith("/pixel/") || path.startsWith("/open/")) &&
    req.method === "GET"
  ) {
    const store = resolveTestAccount(req, url, registry) ?? registry.getDefaultAccount();
    store.recordedTrackerHits.push({
      timestamp: store.nowIso(),
      path,
      query: url.search,
    });
    const pixel = registry.getFixtures()["pixel.png"];
    res.writeHead(200, {
      "Content-Type": "image/png",
      "Content-Length": pixel.data.length,
      "Cache-Control": "no-store",
    });
    res.end(pixel.data);
    return;
  }

  if (path.startsWith("/unsub-target/") && req.method === "POST") {
    const body = (await readRequestBody(req)).toString("utf8");
    const store = resolveTestAccount(req, url, registry) ?? registry.getDefaultAccount();
    store.recordedUnsubHits.push({
      timestamp: store.nowIso(),
      target: path,
      body,
    });
    sendJson(res, 200, { ok: true, unsubscribed: true, target: path });
    return;
  }

  if (path === "/img") {
    const store = resolveTestAccount(req, url, registry) ?? registry.getDefaultAccount();
    await handleImageProxy(req, res, url, store, registry);
    return;
  }

  if (path === "/unsub") {
    const raw = await readRequestBody(req);
    const store = resolveTestAccount(req, url, registry) ?? registry.getDefaultAccount();
    await handleUnsubProxy(req, res, url, raw, store, registry);
    return;
  }

  // --- Authenticated JMAP endpoints ---
  const token = extractBearerToken(req) ?? (path === "/events" ? url.searchParams.get("token") : null);
  const store = registry.getByToken(token);
  if (!store) {
    sendProblemJson(
      res,
      401,
      "urn:ietf:params:jmap:error:unauthorized",
      "Missing or invalid Bearer token",
      { "WWW-Authenticate": 'Bearer realm="Fastermail Fake JMAP"' },
    );
    return;
  }

  if (store.config.latencyMs > 0) {
    await sleep(store.config.latencyMs);
  }

  // --- GET /.well-known/jmap ---
  if (path === "/.well-known/jmap" && req.method === "GET") {
    if (store.config.failNextStatus !== null) {
      const status = store.config.failNextStatus;
      const retryAfter = store.config.failNextRetryAfter;
      store.config.failNextStatus = null;
      store.config.failNextRetryAfter = null;
      sendProblemJson(
        res,
        status,
        "urn:ietf:params:jmap:error:injectedFailure",
        `Injected HTTP ${status} failure`,
        retryAfter ? { "Retry-After": retryAfter } : undefined,
      );
      return;
    }
    sendJson(res, 200, buildSessionDocument(store, baseUrl));
    return;
  }

  // --- POST /jmap ---
  if (path === "/jmap" && req.method === "POST") {
    if (store.config.failNextStatus !== null) {
      const status = store.config.failNextStatus;
      const retryAfter = store.config.failNextRetryAfter;
      store.config.failNextStatus = null;
      store.config.failNextRetryAfter = null;
      sendProblemJson(
        res,
        status,
        status === 429
          ? "urn:ietf:params:jmap:error:limit"
          : "urn:ietf:params:jmap:error:injectedFailure",
        `Injected HTTP ${status} failure`,
        retryAfter ? { "Retry-After": retryAfter } : undefined,
      );
      return;
    }

    let rawBody: Buffer;
    try {
      rawBody = await readRequestBody(req, store.config.maxSizeRequest);
    } catch (err) {
      if (err instanceof Error && err.message === "BODY_TOO_LARGE") {
        sendProblemJson(
          res,
          400,
          "urn:ietf:params:jmap:error:limit",
          `Request exceeds maxSizeRequest (${store.config.maxSizeRequest} bytes)`,
          undefined,
          { limit: "maxSizeRequest" },
        );
        return;
      }
      throw err;
    }

    let jmapReq: JMAPRequest;
    try {
      jmapReq = JSON.parse(rawBody.toString("utf8")) as JMAPRequest;
    } catch {
      sendProblemJson(
        res,
        400,
        "urn:ietf:params:jmap:error:notJSON",
        "Request body is not valid JSON",
      );
      return;
    }

    if (!jmapReq || !Array.isArray(jmapReq.using) || !Array.isArray(jmapReq.methodCalls)) {
      sendProblemJson(
        res,
        400,
        "urn:ietf:params:jmap:error:notRequest",
        "Request must contain 'using' and 'methodCalls' arrays",
      );
      return;
    }

    const supportedCaps = new Set<string>([
      JMAP_CORE_CAPABILITY,
      JMAP_MAIL_CAPABILITY,
      JMAP_SUBMISSION_CAPABILITY,
      ...(store.config.enableContacts ? [JMAP_CONTACTS_CAPABILITY] : []),
    ]);
    for (const cap of jmapReq.using) {
      if (typeof cap !== "string" || !supportedCaps.has(cap)) {
        sendProblemJson(
          res,
          400,
          "urn:ietf:params:jmap:error:unknownCapability",
          `Unsupported capability in 'using': ${String(cap)}`,
        );
        return;
      }
    }

    if (jmapReq.methodCalls.length > store.config.maxCallsInRequest) {
      sendProblemJson(
        res,
        400,
        "urn:ietf:params:jmap:error:limit",
        `methodCalls count (${jmapReq.methodCalls.length}) exceeds maxCallsInRequest (${store.config.maxCallsInRequest})`,
        undefined,
        { limit: "maxCallsInRequest" },
      );
      return;
    }

    const { response, didCommitMutation } = executeJMAPRequest(store, jmapReq);

    // Commit-then-drop fault injection: commit mutation to store, then drop TCP socket with zero response!
    if (store.config.commitThenDrop && didCommitMutation) {
      store.config.commitThenDrop = false;
      req.socket.destroy();
      return;
    }

    sendJson(res, 200, response);
    return;
  }

  // --- POST /upload/:accountId ---
  const uploadMatch = /^\/upload\/([^/]+)$/.exec(path);
  if (uploadMatch && req.method === "POST") {
    const accountId = decodeURIComponent(uploadMatch[1]);
    if (accountId !== store.accountId) {
      sendProblemJson(res, 403, "urn:ietf:params:jmap:error:accountNotFound", "Account mismatch");
      return;
    }
    let data: Buffer;
    try {
      data = await readRequestBody(req, 50_000_000);
    } catch (err) {
      if (err instanceof Error && err.message === "BODY_TOO_LARGE") {
        sendProblemJson(
          res,
          413,
          "urn:ietf:params:jmap:error:limit",
          "Upload exceeds maxSizeUpload (50000000 bytes)",
          undefined,
          { limit: "maxSizeUpload" },
        );
        return;
      }
      throw err;
    }
    const contentType = (req.headers["content-type"] ?? "application/octet-stream")
      .split(";")[0]
      .trim();
    const blobId = store.nextId("blob-up");
    store.blobs.set(blobId, {
      blobId,
      accountId,
      type: contentType || "application/octet-stream",
      name: `${blobId}.bin`,
      data,
    });
    sendJson(res, 201, {
      accountId,
      blobId,
      type: contentType || "application/octet-stream",
      size: data.length,
    });
    return;
  }

  // --- GET /download/:accountId/:blobId/:name ---
  const downloadMatch = /^\/download\/([^/]+)\/([^/]+)\/(.+)$/.exec(path);
  if (downloadMatch && req.method === "GET") {
    const accountId = decodeURIComponent(downloadMatch[1]);
    const blobId = decodeURIComponent(downloadMatch[2]);
    const name = decodeURIComponent(downloadMatch[3]);
    if (accountId !== store.accountId) {
      sendJson(res, 403, { error: "Account mismatch" });
      return;
    }
    const blob = store.blobs.get(blobId);
    if (!blob) {
      sendJson(res, 404, { error: `Blob not found: ${blobId}` });
      return;
    }
    const mimeType = url.searchParams.get("type") || blob.type || "application/octet-stream";
    const totalLength = blob.data.length;
    const safeFileName = name.replace(/["\r\n]/g, "_");
    const rangeHeader = req.headers.range;

    if (rangeHeader) {
      const m = /^bytes=(\d*)-(\d*)$/.exec(rangeHeader.trim());
      if (!m) {
        res.writeHead(416, { "Content-Range": `bytes */${totalLength}` });
        res.end();
        return;
      }
      let start = m[1] === "" ? 0 : Number(m[1]);
      let end = m[2] === "" ? totalLength - 1 : Number(m[2]);
      if (m[1] === "" && m[2] !== "") {
        // Suffix range: bytes=-N
        const suffixLen = Number(m[2]);
        start = Math.max(0, totalLength - suffixLen);
        end = totalLength - 1;
      }
      if (start > end || start >= totalLength || end < 0) {
        res.writeHead(416, { "Content-Range": `bytes */${totalLength}` });
        res.end();
        return;
      }
      end = Math.min(end, totalLength - 1);
      const slice = blob.data.subarray(start, end + 1);
      res.writeHead(206, {
        "Content-Type": mimeType,
        "Content-Length": slice.length,
        "Content-Range": `bytes ${start}-${end}/${totalLength}`,
        "Accept-Ranges": "bytes",
        "Content-Disposition": `inline; filename="${safeFileName}"`,
      });
      res.end(slice);
      return;
    }

    res.writeHead(200, {
      "Content-Type": mimeType,
      "Content-Length": totalLength,
      "Accept-Ranges": "bytes",
      "Content-Disposition": `inline; filename="${safeFileName}"`,
    });
    res.end(blob.data);
    return;
  }

  // --- GET /events (SSE StateChange stream, RFC 8620 §7.3) ---
  if (path === "/events" && req.method === "GET") {
    const typesParam = url.searchParams.get("types");
    const types =
      !typesParam || typesParam === "*"
        ? null
        : new Set(
            typesParam
              .split(",")
              .map((s) => s.trim())
              .filter(Boolean),
          );
    const closeAfter = url.searchParams.get("closeafter") === "state" ? "state" : "no";
    const pingSec = Number(url.searchParams.get("ping") ?? "0");

    res.writeHead(200, {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache, no-transform",
      Connection: "keep-alive",
      "X-Accel-Buffering": "no",
    });
    res.flushHeaders();
    res.write(": connected\n\n");

    const subId = randomUUID();
    store.sseSubscribers.set(subId, { id: subId, res, types, closeAfter });

    let pingTimer: NodeJS.Timeout | null = null;
    if (Number.isFinite(pingSec) && pingSec > 0) {
      const clampedPingSec = Math.max(1, Math.floor(pingSec));
      pingTimer = setInterval(() => {
        try {
          res.write(`event: ping\ndata: ${JSON.stringify({ interval: clampedPingSec })}\n\n`);
        } catch {
          if (pingTimer) clearInterval(pingTimer);
          store.sseSubscribers.delete(subId);
        }
      }, clampedPingSec * 1000);
      pingTimer.unref();
    }

    req.on("close", () => {
      if (pingTimer) clearInterval(pingTimer);
      store.sseSubscribers.delete(subId);
    });
    return;
  }

  sendJson(res, 404, { error: `Not found: ${req.method} ${path}` });
}
