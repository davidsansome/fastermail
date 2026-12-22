import {
  verifyAppAttestAssertion,
  verifyAppAttestAttestation,
} from "./appAttest.js";
import { buildAlertApnsPayload, sendAlertPush, sendSyncPush } from "./apnsSender.js";
import { base64Decode, base64Encode, base64UrlEncode } from "./crypto.js";
import { jsonResponse, readBoundedBytes } from "./http.js";
import {
  decryptCredentials,
  encryptCredentials,
  fetchEmailState,
  fetchNewMail,
  InboxCheckError,
  shouldAlert,
  type EncryptedFastmailCredentials,
  type FastmailCredentials,
  type InboxCheckState,
} from "./inboxCheck.js";
import {
  ALERT_RATE_LIMIT_PER_MINUTE,
  ALERT_RATE_WINDOW_MS,
  ATTEST_CHALLENGE_TTL_MS,
  MAX_WEBHOOK_BODY_BYTES,
  PENDING_VERIFICATION_TTL_MS,
  SYNC_COALESCE_INTERVAL_MS,
  type ApnsEnvironment,
  type AttestChallengeRecord,
  type AttestedKeyRecord,
  type BufferedVerification,
  type ChannelRecord,
  type ChannelStatusResponse,
  type ChannelType,
  type Env,
  type PushKind,
} from "./types.js";

const CHANNEL_KEY = "channel";
const VERIFICATIONS_KEY = "verifications";
const FASTMAIL_KEY = "fastmail";
const INBOX_CHECK_KEY = "inbox_check";
const ATTEST_KEY_KEY = "attested_key";
const ATTEST_CHALLENGE_KEY = "attest_challenge";
const MAX_BUFFERED_VERIFICATIONS = 5;
const MAX_BACKOFF_SECONDS = 15 * 60; // 15 minutes
const BASE_BACKOFF_SECONDS = 60;
const MAX_ALARM_ERROR_RETRIES = 5;
const MAX_TRACKED_CHANNELS_PER_KEY = 2;
/** How long to wait before looking again when Fastmail does not list the new mail yet. */
const NEW_MAIL_RETRY_DELAY_MS = 1_500;
/** An alert that finds nothing new belongs to mail an earlier alert found within this time. */
const RECENT_NEW_MAIL_MS = 2 * 60_000;

/** `reason` is safe to log. */
interface InboxCheckResult {
  forward: boolean;
  reason: string;
}

export class PushChannelDO {
  private readonly state: DurableObjectState;
  private readonly env: Env;
  private readonly fetchFn: typeof fetch;
  private readonly nowFn: () => number;
  private readonly sleepFn: (ms: number) => Promise<void>;
  private stateQueue: Promise<unknown> = Promise.resolve();
  private inboxCheckQueue: Promise<unknown> = Promise.resolve();

  constructor(
    state: DurableObjectState,
    env: Env,
    deps?: {
      fetchFn?: typeof fetch;
      nowFn?: () => number;
      sleepFn?: (ms: number) => Promise<void>;
    },
  ) {
    this.state = state;
    this.env = env;
    this.fetchFn = deps?.fetchFn ?? fetch;
    this.nowFn = deps?.nowFn ?? (() => Date.now());
    this.sleepFn =
      deps?.sleepFn ?? ((ms) => new Promise((resolve) => setTimeout(resolve, ms)));
  }

  /**
   * Serializes read-modify-write storage sections inside the DO so concurrent
   * calls cannot interleave across async storage or WebCrypto awaits.
   * Outbound network `fetch()` calls MUST remain OUTSIDE `runSerialized`.
   */
  private runSerialized<T>(fn: () => Promise<T>): Promise<T> {
    const next = this.stateQueue.then(fn, fn);
    this.stateQueue = next.then(
      () => undefined,
      () => undefined,
    );
    return next;
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const { pathname } = url;

    // Server-side App Attest key & atomic counter endpoints (hosted on `attest:<keyId>` DOs)
    if (request.method === "POST" && pathname === "/attest/challenge") {
      return this.handleAttestChallenge();
    }
    if (request.method === "POST" && pathname === "/attest/verify") {
      return this.handleAttestVerify(request);
    }
    if (request.method === "POST" && pathname === "/attest/assert") {
      return this.handleAttestAssert(request);
    }
    if (request.method === "POST" && pathname === "/attest/track-channel") {
      return this.handleAttestTrackChannel(request);
    }

    // Channel lifecycle & webhook endpoints (hosted on `<channelId>` DOs)
    if (request.method === "POST" && pathname === "/register") {
      return this.handleRegister(request);
    }
    if (request.method === "GET" && pathname === "/channel-auth") {
      return this.handleGetChannelAuth();
    }
    if (request.method === "GET" && pathname === "/verification") {
      return this.handleGetVerification(url);
    }
    if (request.method === "POST" && pathname === "/activate") {
      return this.handleActivate(request);
    }
    if (request.method === "GET" && pathname === "/status") {
      return this.handleGetStatus(url);
    }
    if (request.method === "DELETE" && pathname === "/channel") {
      return this.handleDeleteChannel(url);
    }
    if (request.method === "POST" && pathname === "/webhook/alert") {
      return this.handleAlertWebhook(request);
    }
    if (request.method === "POST" && pathname === "/webhook/sync") {
      return this.handleSyncWebhook(request);
    }

    return jsonResponse({ error: "Not found" }, 404);
  }

  // --- App Attest Key & Atomic Counter Management (`attest:<keyId>` DOs) ---

  private async handleAttestChallenge(): Promise<Response> {
    return this.runSerialized(async () => {
      const now = this.nowFn();
      const rand = new Uint8Array(32);
      crypto.getRandomValues(rand);
      const challenge = base64UrlEncode(rand);
      const record: AttestChallengeRecord = {
        challenge,
        createdAt: now,
        expiresAt: now + ATTEST_CHALLENGE_TTL_MS,
      };
      await this.state.storage.put(ATTEST_CHALLENGE_KEY, record);
      return jsonResponse({ challenge, expiresAt: record.expiresAt }, 200);
    });
  }

  private async handleAttestVerify(request: Request): Promise<Response> {
    const body = (await request.json()) as {
      keyId: string;
      challenge: string;
      attestationObject: string;
    };

    return this.runSerialized(async () => {
      const now = this.nowFn();
      const existingKey = await this.state.storage.get<AttestedKeyRecord>(ATTEST_KEY_KEY);
      if (existingKey) {
        return jsonResponse({ error: "Key is already attested" }, 409);
      }

      const challengeRec =
        await this.state.storage.get<AttestChallengeRecord>(ATTEST_CHALLENGE_KEY);
      // Always consume challenge on first attempt to prevent replay
      await this.state.storage.delete(ATTEST_CHALLENGE_KEY);

      if (
        !challengeRec ||
        challengeRec.challenge !== body.challenge ||
        now > challengeRec.expiresAt
      ) {
        return jsonResponse({ error: "Invalid or expired attestation challenge" }, 401);
      }

      const verified = await verifyAppAttestAttestation({
        keyId: body.keyId,
        challenge: body.challenge,
        attestationObjectBase64: body.attestationObject,
        env: this.env,
      });

      if (!verified.ok || !verified.publicKeySpkiBase64 || !verified.deviceId) {
        return jsonResponse(
          { error: verified.error ?? "Attestation verification failed" },
          401,
        );
      }

      const record: AttestedKeyRecord = {
        keyId: body.keyId,
        deviceId: verified.deviceId,
        publicKeySpkiBase64: verified.publicKeySpkiBase64,
        signCounter: 0,
        attestedAt: now,
        environment: verified.environment ?? "production",
        activeChannelIds: [],
      };
      await this.state.storage.put(ATTEST_KEY_KEY, record);

      return jsonResponse(
        {
          ok: true,
          keyId: record.keyId,
          deviceId: record.deviceId,
          environment: record.environment,
        },
        201,
      );
    });
  }

  /**
   * Atomically verifies an App Attest assertion against the stored public key
   * and advances `signCounter` via serialized CAS so concurrent replays are impossible.
   */
  private async handleAttestAssert(request: Request): Promise<Response> {
    const body = (await request.json()) as {
      keyId: string;
      assertionBase64: string;
      clientDataHashBase64: string;
    };

    return this.runSerialized(async () => {
      const record = await this.state.storage.get<AttestedKeyRecord>(ATTEST_KEY_KEY);
      if (!record || record.keyId !== body.keyId) {
        return jsonResponse(
          { error: "App Attest key is not attested; call /push/attest first" },
          401,
        );
      }

      let clientDataHash: Uint8Array;
      try {
        clientDataHash = base64Decode(body.clientDataHashBase64);
      } catch {
        return jsonResponse({ error: "Invalid clientDataHash" }, 400);
      }

      const result = await verifyAppAttestAssertion({
        keyId: body.keyId,
        assertionBase64: body.assertionBase64,
        clientDataHash,
        attestedPublicKeySpkiBase64: record.publicKeySpkiBase64,
        previousCounter: record.signCounter,
        env: this.env,
      });

      if (!result.ok || result.counter === undefined) {
        return jsonResponse(
          { error: result.error ?? "Assertion verification failed" },
          401,
        );
      }

      // Atomic compare-and-set counter update inside serialized block
      if (result.counter <= record.signCounter) {
        return jsonResponse(
          { error: "App Attest sign counter did not advance (replay)" },
          401,
        );
      }

      record.signCounter = result.counter;
      await this.state.storage.put(ATTEST_KEY_KEY, record);

      return jsonResponse(
        {
          ok: true,
          keyId: record.keyId,
          deviceId: record.deviceId,
          counter: record.signCounter,
        },
        200,
      );
    });
  }

  private async handleAttestTrackChannel(request: Request): Promise<Response> {
    const body = (await request.json()) as { channelId: string };
    return this.runSerialized(async () => {
      const record = await this.state.storage.get<AttestedKeyRecord>(ATTEST_KEY_KEY);
      if (!record) {
        return jsonResponse({ supersededChannelIds: [] }, 200);
      }
      const next = [...record.activeChannelIds, body.channelId];
      const superseded: string[] = [];
      while (next.length > MAX_TRACKED_CHANNELS_PER_KEY) {
        const evicted = next.shift();
        if (evicted && evicted !== body.channelId) {
          superseded.push(evicted);
        }
      }
      record.activeChannelIds = next;
      await this.state.storage.put(ATTEST_KEY_KEY, record);
      return jsonResponse({ supersededChannelIds: superseded }, 200);
    });
  }

  // --- Channel Lifecycle Endpoints ---

  private async handleRegister(request: Request): Promise<Response> {
    const body = (await request.json()) as {
      channelId: string;
      deviceId: string;
      deviceToken: string;
      apnsEnvironment: ApnsEnvironment;
      channelType: ChannelType;
      attestedKeyId?: string;
      fastmail?: FastmailCredentials;
    };
    const encryptedCredentials = body.fastmail
      ? await encryptCredentials(
          this.env.FASTERMAIL_MASTER_SECRET,
          body.channelId,
          body.fastmail,
        )
      : undefined;

    return this.runSerialized(async () => {
      const existing = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      const now = this.nowFn();
      const pendingExpiresAt = now + PENDING_VERIFICATION_TTL_MS;

      const record: ChannelRecord = {
        channelId: body.channelId,
        generation: (existing?.generation ?? 0) + 1,
        deviceId: body.deviceId,
        deviceToken: body.deviceToken,
        apnsEnvironment: body.apnsEnvironment,
        channelType: body.channelType,
        state: "pendingVerification",
        attestedKeyId: body.attestedKeyId,
        createdAt: now,
        updatedAt: now,
        pendingExpiresAt,
        alertTimestamps: [],
        sentAlertCount: 0,
        sentSyncCount: 0,
        consecutiveBackoffs: 0,
        alarmErrorRetries: 0,
      };

      await this.state.storage.put(CHANNEL_KEY, record);
      await this.state.storage.put(VERIFICATIONS_KEY, [] as BufferedVerification[]);
      await this.state.storage.delete(INBOX_CHECK_KEY);
      if (encryptedCredentials) {
        await this.state.storage.put(FASTMAIL_KEY, encryptedCredentials);
      } else {
        await this.state.storage.delete(FASTMAIL_KEY);
      }
      // Auto-expire unactivated pendingVerification channels after 15 minutes
      await this.state.storage.setAlarm(pendingExpiresAt);

      return jsonResponse(
        {
          channelId: record.channelId,
          state: record.state,
          channelType: record.channelType,
          apnsEnvironment: record.apnsEnvironment,
          pendingExpiresAt,
        },
        201,
      );
    });
  }

  private async handleGetChannelAuth(): Promise<Response> {
    return this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!record) {
        return jsonResponse({ exists: false }, 404);
      }
      return jsonResponse({
        exists: true,
        deviceId: record.deviceId,
        attestedKeyId: record.attestedKeyId,
      });
    });
  }

  private async handleGetVerification(url: URL): Promise<Response> {
    return this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!record) {
        return jsonResponse({ error: "Channel not found" }, 404);
      }

      const deviceId = url.searchParams.get("deviceId");
      if (deviceId && deviceId !== record.deviceId) {
        return jsonResponse({ error: "Device mismatch" }, 403);
      }

      const typeFilter = url.searchParams.get("type") as PushKind | null;
      const all =
        (await this.state.storage.get<BufferedVerification[]>(VERIFICATIONS_KEY)) ?? [];
      const filtered =
        typeFilter === "alert" || typeFilter === "sync"
          ? all.filter((v) => v.kind === typeFilter)
          : all;

      const latestAlert = [...all].reverse().find((v) => v.kind === "alert");
      const latestSync = [...all].reverse().find((v) => v.kind === "sync");

      return jsonResponse({
        channelId: record.channelId,
        state: record.state,
        verifications: filtered,
        alert: latestAlert,
        sync: latestSync,
      });
    });
  }

  private async handleActivate(request: Request): Promise<Response> {
    const body = (await request.json()) as { deviceId: string };
    const response = await this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!record) {
        return jsonResponse({ error: "Channel not found" }, 404);
      }

      if (body.deviceId !== record.deviceId) {
        return jsonResponse({ error: "Device mismatch" }, 403);
      }

      const now = this.nowFn();
      const wasPending = record.state === "pendingVerification";
      record.state = "active";
      record.activatedAt = record.activatedAt ?? now;
      record.pendingExpiresAt = undefined;
      record.updatedAt = now;

      await this.state.storage.put(CHANNEL_KEY, record);
      await this.state.storage.delete(VERIFICATIONS_KEY);
      if (wasPending && !record.pendingSync) {
        await this.state.storage.deleteAlarm();
      }

      return jsonResponse({
        channelId: record.channelId,
        state: record.state,
        activatedAt: record.activatedAt,
      });
    });
    if (response.ok) {
      // Remember where the mailbox stands now, so the first alert can already be checked.
      await this.runInboxCheck((credentials, check) =>
        this.startInboxCheck(credentials, check),
      ).catch(() => undefined);
    }
    return response;
  }

  private async handleGetStatus(url: URL): Promise<Response> {
    return this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      const channelIdParam = url.searchParams.get("channelId") ?? "";
      if (!record) {
        const resp: ChannelStatusResponse = {
          exists: false,
          channelId: channelIdParam,
        };
        return jsonResponse(resp, 404);
      }

      const deviceId = url.searchParams.get("deviceId");
      if (deviceId && deviceId !== record.deviceId) {
        return jsonResponse({ error: "Device mismatch" }, 403);
      }

      const verifications =
        (await this.state.storage.get<BufferedVerification[]>(VERIFICATIONS_KEY)) ?? [];

      const resp: ChannelStatusResponse = {
        exists: true,
        channelId: record.channelId,
        state: record.state,
        channelType: record.channelType,
        apnsEnvironment: record.apnsEnvironment,
        createdAt: record.createdAt,
        activatedAt: record.activatedAt,
        sentAlertCount: record.sentAlertCount,
        sentSyncCount: record.sentSyncCount,
        lastAlertAt: record.lastAlertAt,
        lastSyncAt: record.lastSyncAt,
        pendingSyncCount: record.pendingSync?.coalescedCount ?? 0,
        bufferedVerificationCount: verifications.length,
        lastApnsStatus: record.lastApnsStatus,
        lastApnsReason: record.lastApnsReason,
        backoffUntil: record.backoffUntil,
      };

      return jsonResponse(resp, 200);
    });
  }

  private async handleDeleteChannel(url: URL): Promise<Response> {
    return this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!record) {
        return jsonResponse({ ok: true, deleted: false }, 200);
      }
      const deviceId = url.searchParams.get("deviceId");
      if (deviceId && deviceId !== record.deviceId) {
        return jsonResponse({ error: "Device mismatch" }, 403);
      }
      await this.deleteChannelUnsafe();
      return jsonResponse({ ok: true, deleted: true }, 200);
    });
  }

  private async bufferVerificationUnsafe(
    kind: PushKind,
    request: Request,
    rawBody: Uint8Array,
  ): Promise<Response> {
    const existing =
      (await this.state.storage.get<BufferedVerification[]>(VERIFICATIONS_KEY)) ?? [];

    const entry: BufferedVerification = {
      kind,
      ciphertextBase64: base64Encode(rawBody),
      contentEncoding: request.headers.get("content-encoding") ?? undefined,
      encryption: request.headers.get("encryption") ?? undefined,
      cryptoKey: request.headers.get("crypto-key") ?? undefined,
      contentType: request.headers.get("content-type") ?? undefined,
      receivedAt: this.nowFn(),
    };

    const updated = [...existing, entry].slice(-MAX_BUFFERED_VERIFICATIONS);
    await this.state.storage.put(VERIFICATIONS_KEY, updated);

    return jsonResponse(
      {
        ok: true,
        buffered: true,
        kind,
        state: "pendingVerification",
      },
      202,
    );
  }

  /**
   * Runs `fn` with this channel's decrypted Fastmail credentials and stores the check state it
   * returns. Runs are queued so that two alerts never count the same mail, but the Fastmail
   * request stays outside `runSerialized`. Returns undefined if the channel has no credentials.
   */
  private runInboxCheck<T>(
    fn: (
      credentials: FastmailCredentials,
      check: InboxCheckState,
    ) => Promise<{ check: InboxCheckState; result: T }>,
  ): Promise<T | undefined> {
    const run = async (): Promise<T | undefined> => {
      const loaded = await this.runSerialized(async () => ({
        record: await this.state.storage.get<ChannelRecord>(CHANNEL_KEY),
        stored: await this.state.storage.get<EncryptedFastmailCredentials>(FASTMAIL_KEY),
        check: (await this.state.storage.get<InboxCheckState>(INBOX_CHECK_KEY)) ?? {},
      }));
      const { record, stored } = loaded;
      if (!record || record.state !== "active" || !stored) return undefined;

      const credentials = await decryptCredentials(
        this.env.FASTERMAIL_MASTER_SECRET,
        record.channelId,
        stored,
      );
      const { check, result } = await fn(credentials, loaded.check);
      // `alertOwed` may have been set by another alert while Fastmail was answering.
      await this.putInboxCheck(record.generation, ({ alertOwed }) => ({ ...check, alertOwed }));
      return result;
    };
    const next = this.inboxCheckQueue.then(run, run);
    this.inboxCheckQueue = next.catch(() => undefined);
    return next;
  }

  /** Updates the check state unless the channel was deleted or replaced in the meantime. */
  private putInboxCheck(
    generation: number,
    update: (current: InboxCheckState) => InboxCheckState,
  ): Promise<void> {
    return this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (record?.generation !== generation) return;
      const current = (await this.state.storage.get<InboxCheckState>(INBOX_CHECK_KEY)) ?? {};
      await this.state.storage.put(INBOX_CHECK_KEY, update(current));
    });
  }

  private async startInboxCheck(
    credentials: FastmailCredentials,
    check: InboxCheckState,
  ): Promise<{ check: InboxCheckState; result: void }> {
    const emailState = await fetchEmailState(credentials, this.fetchFn);
    return { check: { ...check, emailState }, result: undefined };
  }

  /**
   * Asks Fastmail whether this alert is about new Inbox mail. Forwards whenever the answer is
   * unknown: an unnecessary notification is better than a missed email.
   */
  private async checkInbox(): Promise<InboxCheckResult> {
    const attempt = () =>
      this.runInboxCheck<InboxCheckResult | "nothingNew">(async (credentials, check) => {
        if (check.emailState === undefined) {
          const started = await this.startInboxCheck(credentials, check);
          return { check: started.check, result: { forward: true, reason: "noBaseline" } };
        }
        const mail = await fetchNewMail(credentials, check.emailState, this.fetchFn);
        const next: InboxCheckState = { ...check, emailState: mail.emailState };
        if (mail.emails.length > 0) next.lastNewMailAt = this.nowFn();
        if (shouldAlert(mail)) {
          return { check: next, result: { forward: true, reason: "inbox" } };
        }
        if (check.alertOwed) {
          return { check: next, result: { forward: true, reason: "owed" } };
        }
        if (mail.emails.length > 0) {
          return { check: next, result: { forward: false, reason: "notInbox" } };
        }
        return { check: next, result: "nothingNew" };
      });

    try {
      let result = await attempt();
      if (result === "nothingNew") {
        await this.sleepFn(NEW_MAIL_RETRY_DELAY_MS);
        result = await attempt();
      }
      if (result === "nothingNew") {
        const lastNewMailAt = await this.runSerialized(
          async () =>
            (await this.state.storage.get<InboxCheckState>(INBOX_CHECK_KEY))?.lastNewMailAt,
        );
        return lastNewMailAt !== undefined &&
          this.nowFn() - lastNewMailAt < RECENT_NEW_MAIL_MS
          ? { forward: false, reason: "alreadyChecked" }
          : { forward: true, reason: "nothingNew" };
      }
      return result ?? { forward: true, reason: "off" };
    } catch (error) {
      const reason = error instanceof InboxCheckError ? error.code : "failed";
      if (reason === "cannotCalculateChanges" || reason === "tooManyChanges") {
        await this.runInboxCheck((credentials, check) =>
          this.startInboxCheck(credentials, check),
        ).catch(() => undefined);
      }
      return { forward: true, reason };
    }
  }

  /** Forwards an alert to APNs, but only for new Inbox mail once the channel is active. */
  private async handleAlertWebhook(request: Request): Promise<Response> {
    const generation = await this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      return record?.state === "active" ? record.generation : undefined;
    });
    if (generation === undefined) {
      return this.deliverAlert(request);
    }

    const { forward, reason } = await this.checkInbox();
    if (!forward) {
      await request.body?.cancel();
      return jsonResponse({ ok: true, delivered: false, inboxCheck: reason }, 200);
    }

    const response = await this.deliverAlert(request);
    if (reason === "inbox" || reason === "owed") {
      // The mail counts as looked at now, so remember if its alert still has to go out.
      await this.putInboxCheck(generation, (check) => ({ ...check, alertOwed: !response.ok }));
    }
    const body = (await response.json()) as Record<string, unknown>;
    return jsonResponse(
      { ...body, inboxCheck: reason },
      response.status,
      Object.fromEntries(response.headers),
    );
  }

  private async deliverAlert(request: Request): Promise<Response> {
    const rawBody = await readBoundedBytes(request, MAX_WEBHOOK_BODY_BYTES);
    if (rawBody === null) {
      return jsonResponse({ error: "Webhook payload too large" }, 413);
    }

    const ciphertextBase64 = base64Encode(rawBody);
    const contentEncoding = request.headers.get("content-encoding") ?? undefined;
    const encryption = request.headers.get("encryption") ?? undefined;
    const cryptoKey = request.headers.get("crypto-key") ?? undefined;

    // Phase 1 (serialized): check state, buffer if pending, validate APNs payload budget, or reserve rate-limit slot before APNs I/O
    const prep = await this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!record) {
        return { earlyResponse: jsonResponse({ error: "Channel not found or unregistered" }, 410) };
      }
      if (record.channelType === "sync") {
        return {
          earlyResponse: jsonResponse(
            { error: "Alert webhook rejected on sync-only channel" },
            403,
          ),
        };
      }
      if (record.state === "pendingVerification") {
        return {
          earlyResponse: await this.bufferVerificationUnsafe("alert", request, rawBody),
        };
      }

      // Reject oversized alert payloads before consuming rate-limit budget so attackers cannot
      // force unauthenticated truncated pushes or burn the alert quota with padded bodies.
      const checkedPayload = await buildAlertApnsPayload({
        channelId: record.channelId,
        ciphertextBase64,
        contentEncoding,
        encryption,
        cryptoKey,
      });
      if (checkedPayload === null) {
        return {
          earlyResponse: jsonResponse(
            { error: "Alert webhook payload exceeds APNs 4096-byte budget" },
            413,
          ),
        };
      }

      const now = this.nowFn();
      if (record.backoffUntil && now < record.backoffUntil) {
        const retryAfter = Math.max(1, Math.ceil((record.backoffUntil - now) / 1000));
        return {
          earlyResponse: jsonResponse(
            { error: "APNs backoff active", retryAfterSeconds: retryAfter },
            429,
            { "retry-after": String(retryAfter) },
          ),
        };
      }

      const windowCutoff = now - ALERT_RATE_WINDOW_MS;
      const recentTimestamps = record.alertTimestamps.filter((ts) => ts > windowCutoff);
      if (recentTimestamps.length >= ALERT_RATE_LIMIT_PER_MINUTE) {
        const oldest = recentTimestamps[0] ?? now;
        const retryAfter = Math.max(
          1,
          Math.ceil((oldest + ALERT_RATE_WINDOW_MS - now) / 1000),
        );
        record.alertTimestamps = recentTimestamps;
        await this.state.storage.put(CHANNEL_KEY, record);
        return {
          earlyResponse: jsonResponse(
            { error: "Alert rate limit exceeded", retryAfterSeconds: retryAfter },
            429,
            { "retry-after": String(retryAfter) },
          ),
        };
      }

      // Reserve slot atomically BEFORE outbound APNs fetch so concurrent alerts cannot bypass 10/min
      recentTimestamps.push(now);
      record.alertTimestamps = recentTimestamps;
      record.updatedAt = now;
      await this.state.storage.put(CHANNEL_KEY, record);

      return {
        send: {
          now,
          generation: record.generation,
          channelId: record.channelId,
          deviceToken: record.deviceToken,
          apnsEnvironment: record.apnsEnvironment,
        },
      };
    });

    if ("earlyResponse" in prep && prep.earlyResponse) {
      return prep.earlyResponse;
    }

    const { send } = prep as {
      send: {
        now: number;
        generation: number;
        channelId: string;
        deviceToken: string;
        apnsEnvironment: ApnsEnvironment;
      };
    };

    // Phase 2 (non-serialized): outbound APNs delivery
    const result = await sendAlertPush(
      this.env,
      {
        channelId: send.channelId,
        deviceToken: send.deviceToken,
        apnsEnvironment: send.apnsEnvironment,
        ciphertextBase64,
        contentEncoding,
        encryption,
        cryptoKey,
        collapseId: request.headers.get("x-collapse-id") ?? undefined,
        nowSeconds: Math.floor(send.now / 1000),
      },
      this.fetchFn,
    );

    // Phase 3 (serialized): re-read record & check generation so deletes are NEVER undone
    return this.runSerialized(async () => {
      const fresh = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!fresh || fresh.generation !== send.generation) {
        // Channel was deleted or superseded while APNs fetch was in-flight
        return jsonResponse({ error: "Channel deleted during delivery" }, 410);
      }

      if (result.shouldDeleteChannel) {
        await this.deleteChannelUnsafe();
        return jsonResponse(
          {
            error: "Device token unregistered; channel deleted",
            apnsStatus: result.status,
            reason: result.reason,
          },
          410,
        );
      }

      const doneAt = this.nowFn();
      fresh.lastApnsStatus = result.status;
      fresh.lastApnsReason = result.reason;
      fresh.updatedAt = doneAt;

      if (result.ok) {
        fresh.sentAlertCount += 1;
        fresh.lastAlertAt = doneAt;
        fresh.backoffUntil = undefined;
        fresh.consecutiveBackoffs = 0;
        await this.state.storage.put(CHANNEL_KEY, fresh);
        return jsonResponse({ ok: true, apnsId: result.apnsId }, 200);
      }

      if (result.shouldBackoff) {
        const backoffSeconds = this.computeBackoffSeconds(
          fresh.consecutiveBackoffs,
          result.retryAfterSeconds,
        );
        fresh.consecutiveBackoffs += 1;
        fresh.backoffUntil = doneAt + backoffSeconds * 1000;
        await this.state.storage.put(CHANNEL_KEY, fresh);
        return jsonResponse(
          {
            error: "APNs rate limited; backing off",
            apnsStatus: result.status,
            reason: result.reason,
            retryAfterSeconds: backoffSeconds,
          },
          429,
          { "retry-after": String(backoffSeconds) },
        );
      }

      await this.state.storage.put(CHANNEL_KEY, fresh);
      return jsonResponse(
        {
          error: "APNs delivery failed",
          apnsStatus: result.status,
          reason: result.reason,
        },
        502,
      );
    });
  }

  private async handleSyncWebhook(request: Request): Promise<Response> {
    const rawBody = await readBoundedBytes(request, MAX_WEBHOOK_BODY_BYTES);
    if (rawBody === null) {
      return jsonResponse({ error: "Webhook payload too large" }, 413);
    }

    // Phase 1 (serialized): check state, coalesce if inside window, or reserve lastSyncSentAt
    const prep = await this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!record) {
        return { earlyResponse: jsonResponse({ error: "Channel not found or unregistered" }, 410) };
      }
      if (record.channelType === "alert") {
        return {
          earlyResponse: jsonResponse(
            { error: "Sync webhook rejected on alert-only channel" },
            403,
          ),
        };
      }
      if (record.state === "pendingVerification") {
        return {
          earlyResponse: await this.bufferVerificationUnsafe("sync", request, rawBody),
        };
      }

      const now = this.nowFn();
      const nextWindowAt =
        record.lastSyncSentAt !== undefined
          ? record.lastSyncSentAt + SYNC_COALESCE_INTERVAL_MS
          : 0;
      const earliestAllowedAt = Math.max(nextWindowAt, record.backoffUntil ?? 0);

      if (now < earliestAllowedAt || record.pendingSync) {
        const scheduledAt = Math.max(earliestAllowedAt, now);
        record.pendingSync = record.pendingSync
          ? {
              ...record.pendingSync,
              lastReceivedAt: now,
              coalescedCount: record.pendingSync.coalescedCount + 1,
            }
          : {
              firstReceivedAt: now,
              lastReceivedAt: now,
              coalescedCount: 1,
            };
        record.updatedAt = now;
        await this.state.storage.put(CHANNEL_KEY, record);
        await this.state.storage.setAlarm(scheduledAt);

        return {
          earlyResponse: jsonResponse(
            {
              ok: true,
              delivered: false,
              coalesced: true,
              scheduledAt,
              coalescedCount: record.pendingSync.coalescedCount,
            },
            202,
          ),
        };
      }

      // Reserve the 2-minute sync window BEFORE awaiting APNs so concurrent syncs coalesce cleanly
      record.lastSyncSentAt = now;
      record.updatedAt = now;
      await this.state.storage.put(CHANNEL_KEY, record);

      return {
        send: {
          now,
          generation: record.generation,
          channelId: record.channelId,
          deviceToken: record.deviceToken,
          apnsEnvironment: record.apnsEnvironment,
        },
      };
    });

    if ("earlyResponse" in prep && prep.earlyResponse) {
      return prep.earlyResponse;
    }

    const { send } = prep as {
      send: {
        now: number;
        generation: number;
        channelId: string;
        deviceToken: string;
        apnsEnvironment: ApnsEnvironment;
      };
    };

    // Phase 2 (non-serialized): outbound APNs silent push
    const result = await sendSyncPush(
      this.env,
      {
        channelId: send.channelId,
        deviceToken: send.deviceToken,
        apnsEnvironment: send.apnsEnvironment,
        collapseId: request.headers.get("x-collapse-id") ?? undefined,
        nowSeconds: Math.floor(send.now / 1000),
      },
      this.fetchFn,
    );

    // Phase 3 (serialized): re-read record & check generation
    return this.runSerialized(async () => {
      const fresh = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!fresh || fresh.generation !== send.generation) {
        return jsonResponse({ error: "Channel deleted during delivery" }, 410);
      }

      if (result.shouldDeleteChannel) {
        await this.deleteChannelUnsafe();
        return jsonResponse(
          {
            error: "Device token unregistered; channel deleted",
            apnsStatus: result.status,
            reason: result.reason,
          },
          410,
        );
      }

      const doneAt = this.nowFn();
      fresh.lastApnsStatus = result.status;
      fresh.lastApnsReason = result.reason;
      fresh.updatedAt = doneAt;

      if (result.ok) {
        fresh.sentSyncCount += 1;
        fresh.lastSyncAt = doneAt;
        fresh.backoffUntil = undefined;
        fresh.consecutiveBackoffs = 0;
        fresh.alarmErrorRetries = 0;
        await this.state.storage.put(CHANNEL_KEY, fresh);
        return jsonResponse(
          { ok: true, delivered: true, coalesced: false, apnsId: result.apnsId },
          200,
        );
      }

      if (result.shouldBackoff || result.shouldRefreshToken) {
        const backoffSeconds = this.computeBackoffSeconds(
          fresh.consecutiveBackoffs,
          result.retryAfterSeconds,
        );
        const retryAt = doneAt + backoffSeconds * 1000;
        if (result.shouldBackoff) {
          fresh.consecutiveBackoffs += 1;
          fresh.backoffUntil = retryAt;
        }
        // Merge into pendingSync without overwriting any sync that arrived during APNs fetch
        fresh.pendingSync = fresh.pendingSync
          ? {
              ...fresh.pendingSync,
              coalescedCount: fresh.pendingSync.coalescedCount + 1,
            }
          : {
              firstReceivedAt: send.now,
              lastReceivedAt: send.now,
              coalescedCount: 1,
            };
        await this.state.storage.put(CHANNEL_KEY, fresh);
        await this.state.storage.setAlarm(retryAt);

        return jsonResponse(
          {
            ok: true,
            delivered: false,
            coalesced: true,
            scheduledAt: retryAt,
            reason: result.reason,
          },
          202,
        );
      }

      await this.state.storage.put(CHANNEL_KEY, fresh);
      return jsonResponse(
        {
          error: "APNs silent push delivery failed",
          apnsStatus: result.status,
          reason: result.reason,
        },
        502,
      );
    });
  }

  /**
   * Durable Object alarm handler for BOTH:
   * 1) Auto-expiring abandoned `pendingVerification` channels after 15 minutes
   * 2) Trailing-edge delivery of coalesced silent sync pushes (max 1 per 2 min,
   *    never dropping a final change even if a new sync arrives mid-fetch!).
   */
  async alarm(): Promise<void> {
    const prep = await this.runSerialized(async () => {
      const record = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!record) return null;

      const now = this.nowFn();

      // 1. Pending verification TTL cleanup
      if (record.state === "pendingVerification") {
        if (record.pendingExpiresAt !== undefined && now >= record.pendingExpiresAt) {
          await this.deleteChannelUnsafe();
        } else if (record.pendingExpiresAt !== undefined) {
          await this.state.storage.setAlarm(record.pendingExpiresAt);
        }
        return null;
      }

      if (record.state !== "active" || !record.pendingSync) {
        return null;
      }

      const nextWindowAt =
        record.lastSyncSentAt !== undefined
          ? record.lastSyncSentAt + SYNC_COALESCE_INTERVAL_MS
          : 0;
      const earliestAllowedAt = Math.max(nextWindowAt, record.backoffUntil ?? 0);

      if (now < earliestAllowedAt) {
        await this.state.storage.setAlarm(earliestAllowedAt);
        return null;
      }

      // Reserve window + snapshot pendingSync timestamp BEFORE awaiting APNs
      const snapshotLastReceivedAt = record.pendingSync.lastReceivedAt;
      record.lastSyncSentAt = now;
      record.updatedAt = now;
      await this.state.storage.put(CHANNEL_KEY, record);

      return {
        now,
        generation: record.generation,
        snapshotLastReceivedAt,
        channelId: record.channelId,
        deviceToken: record.deviceToken,
        apnsEnvironment: record.apnsEnvironment,
      };
    });

    if (!prep) return;

    const result = await sendSyncPush(
      this.env,
      {
        channelId: prep.channelId,
        deviceToken: prep.deviceToken,
        apnsEnvironment: prep.apnsEnvironment,
        nowSeconds: Math.floor(prep.now / 1000),
      },
      this.fetchFn,
    );

    await this.runSerialized(async () => {
      const fresh = await this.state.storage.get<ChannelRecord>(CHANNEL_KEY);
      if (!fresh || fresh.generation !== prep.generation) {
        // Channel was deleted during APNs fetch — do NOT resurrect it
        return;
      }

      if (result.shouldDeleteChannel) {
        await this.deleteChannelUnsafe();
        return;
      }

      const doneAt = this.nowFn();
      fresh.lastApnsStatus = result.status;
      fresh.lastApnsReason = result.reason;
      fresh.updatedAt = doneAt;

      if (result.ok) {
        fresh.sentSyncCount += 1;
        fresh.lastSyncAt = doneAt;
        fresh.backoffUntil = undefined;
        fresh.consecutiveBackoffs = 0;
        fresh.alarmErrorRetries = 0;

        // Only clear pendingSync if NO newer sync arrived while APNs fetch was in-flight!
        if (
          fresh.pendingSync &&
          fresh.pendingSync.lastReceivedAt <= prep.snapshotLastReceivedAt
        ) {
          fresh.pendingSync = undefined;
        } else if (fresh.pendingSync) {
          // A newer sync arrived mid-fetch: keep it and schedule next trailing-edge alarm!
          await this.state.storage.setAlarm(prep.now + SYNC_COALESCE_INTERVAL_MS);
        }

        await this.state.storage.put(CHANNEL_KEY, fresh);
        return;
      }

      if (result.shouldBackoff) {
        const backoffSeconds = this.computeBackoffSeconds(
          fresh.consecutiveBackoffs,
          result.retryAfterSeconds,
        );
        fresh.consecutiveBackoffs += 1;
        fresh.backoffUntil = doneAt + backoffSeconds * 1000;
        await this.state.storage.put(CHANNEL_KEY, fresh);
        await this.state.storage.setAlarm(fresh.backoffUntil);
        return;
      }

      // Separate alarm retry counter for 5xx / provider token refresh so alerts aren't blocked
      if (
        (result.status >= 500 || result.shouldRefreshToken) &&
        fresh.alarmErrorRetries < MAX_ALARM_ERROR_RETRIES
      ) {
        const retrySeconds = this.computeBackoffSeconds(fresh.alarmErrorRetries);
        fresh.alarmErrorRetries += 1;
        await this.state.storage.put(CHANNEL_KEY, fresh);
        await this.state.storage.setAlarm(doneAt + retrySeconds * 1000);
        return;
      }

      // Permanent non-retryable 4xx failure
      if (
        fresh.pendingSync &&
        fresh.pendingSync.lastReceivedAt <= prep.snapshotLastReceivedAt
      ) {
        fresh.pendingSync = undefined;
      }
      await this.state.storage.put(CHANNEL_KEY, fresh);
    });
  }

  private computeBackoffSeconds(
    consecutiveCount: number,
    retryAfterSeconds?: number,
  ): number {
    if (retryAfterSeconds !== undefined && retryAfterSeconds > 0) {
      return Math.min(MAX_BACKOFF_SECONDS, retryAfterSeconds);
    }
    const exp = BASE_BACKOFF_SECONDS * Math.pow(2, Math.min(consecutiveCount, 6));
    return Math.min(MAX_BACKOFF_SECONDS, exp);
  }

  private async deleteChannelUnsafe(): Promise<void> {
    await this.state.storage.deleteAlarm();
    await this.state.storage.deleteAll();
  }
}
