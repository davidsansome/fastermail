import assert from "node:assert/strict";
import { createECDH, randomBytes } from "node:crypto";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { after, before, describe, it } from "node:test";
import {
  deriveDeviceKey,
  signProxyMessage,
  signProxyMessageHex,
} from "../src/proxy.ts";
import { startFakeJMAPServer } from "../src/server.ts";
import type { FakeJMAPServerHandle } from "../src/server.ts";
import { DEFAULT_DEVICE_MASTER_SECRET } from "../src/store.ts";
import { JMAP_CORE_CAPABILITY, JMAP_MAIL_CAPABILITY } from "../src/types.ts";
import { bufferToBase64url, decryptWebPushPayload } from "../src/webpush.ts";

let srv: FakeJMAPServerHandle;
let accountId: string;
let token: string;

describe("Blobs (Range), SSE StateChange, RFC 8291 PushSubscription, and /img + /unsub Proxy", () => {
  before(async () => {
    srv = await startFakeJMAPServer({ port: 0 });
    const res = await fetch(`${srv.url}/__test/accounts`, { method: "POST" });
    const data = (await res.json()) as { accountId: string; token: string };
    accountId = data.accountId;
    token = data.token;
  });

  after(async () => {
    await srv.close();
  });

  it("uploads blobs and downloads with proper MIME, Content-Length, and HTTP Range requests", async () => {
    const payload = Buffer.from("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ", "utf8");
    const upResp = await fetch(`${srv.url}/upload/${accountId}`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "text/plain",
      },
      body: payload,
    });
    assert.equal(upResp.status, 201);
    const uploaded = (await upResp.json()) as {
      accountId: string;
      blobId: string;
      type: string;
      size: number;
    };
    assert.equal(uploaded.accountId, accountId);
    assert.equal(uploaded.size, payload.length);

    // Full download
    const full = await fetch(
      `${srv.url}/download/${accountId}/${uploaded.blobId}/sample.txt?type=text/plain`,
      { headers: { Authorization: `Bearer ${token}` } },
    );
    assert.equal(full.status, 200);
    assert.equal(full.headers.get("content-type"), "text/plain");
    assert.equal(Number(full.headers.get("content-length")), payload.length);
    assert.equal(full.headers.get("accept-ranges"), "bytes");
    assert.equal(await full.text(), payload.toString("utf8"));

    // Byte range 0-9 -> 206 Partial Content
    const partial = await fetch(
      `${srv.url}/download/${accountId}/${uploaded.blobId}/sample.txt`,
      { headers: { Authorization: `Bearer ${token}`, Range: "bytes=0-9" } },
    );
    assert.equal(partial.status, 206);
    assert.equal(partial.headers.get("content-range"), `bytes 0-9/${payload.length}`);
    assert.equal(await partial.text(), "0123456789");

    // Out-of-bounds range -> 416
    const badRange = await fetch(
      `${srv.url}/download/${accountId}/${uploaded.blobId}/sample.txt`,
      { headers: { Authorization: `Bearer ${token}`, Range: "bytes=999-1200" } },
    );
    assert.equal(badRange.status, 416);
  });

  it("streams real-time SSE StateChange events on /__test/deliver", async () => {
    const controller = new AbortController();
    const sseResp = await fetch(`${srv.url}/events?types=Email,Mailbox&closeafter=state`, {
      headers: { Authorization: `Bearer ${token}` },
      signal: controller.signal,
    });
    assert.equal(sseResp.status, 200);
    assert.ok(sseResp.headers.get("content-type")?.includes("text/event-stream"));

    // Trigger delivery
    const deliverPromise = fetch(`${srv.url}/__test/deliver`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ subject: "Live SSE Email" }),
    });

    const sseText = await sseResp.text();
    const deliverRes = await deliverPromise;
    assert.equal(deliverRes.status, 201);

    assert.ok(sseText.includes("event: state"));
    const dataLine = sseText
      .split("\n")
      .find((line) => line.startsWith("data: "));
    assert.ok(dataLine);
    const parsed = JSON.parse(dataLine!.slice("data: ".length)) as {
      "@type": string;
      changed: Record<string, Record<string, string>>;
    };
    assert.equal(parsed["@type"], "StateChange");
    assert.ok(parsed.changed[accountId].Email);
    assert.ok(parsed.changed[accountId].Mailbox);
  });

  it("handles PushSubscription two-step RFC 8291 PushVerification, EmailDelivery push, and expiry", async () => {
    // Spin up a local webhook collector
    const receivedWebhooks: Array<{ contentEncoding: string | undefined; body: Buffer }> = [];
    const webhookServer = createServer((req, res) => {
      const chunks: Buffer[] = [];
      req.on("data", (c: Buffer) => chunks.push(c));
      req.on("end", () => {
        receivedWebhooks.push({
          contentEncoding: req.headers["content-encoding"],
          body: Buffer.concat(chunks),
        });
        res.writeHead(200);
        res.end("ok");
      });
    });
    await new Promise<void>((resolve) => webhookServer.listen(0, "127.0.0.1", () => resolve()));
    const webhookPort = (webhookServer.address() as AddressInfo).port;
    const webhookUrl = `http://127.0.0.1:${webhookPort}/push`;

    try {
      // Generate real client P-256 ECDH keypair + 16-byte auth secret
      const ecdh = createECDH("prime256v1");
      ecdh.generateKeys();
      const uaPublicB64 = bufferToBase64url(ecdh.getPublicKey());
      const uaPrivate = ecdh.getPrivateKey();
      const authSecret = randomBytes(16);
      const authB64 = bufferToBase64url(authSecret);

      // 1. Create PushSubscription -> fires RFC 8291 encrypted PushVerification
      const createResp = await fetch(`${srv.url}/jmap`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          using: [JMAP_CORE_CAPABILITY, JMAP_MAIL_CAPABILITY],
          methodCalls: [
            [
              "PushSubscription/set",
              {
                create: {
                  ps1: {
                    deviceClientId: "ios-device-1",
                    url: webhookUrl,
                    keys: { p256dh: uaPublicB64, auth: authB64 },
                    types: ["EmailDelivery"],
                  },
                },
              },
              "p1",
            ],
          ],
        }),
      });
      const createJson = (await createResp.json()) as {
        methodResponses: Array<[string, { created: Record<string, { id: string }> }, string]>;
      };
      const subId = createJson.methodResponses[0][1].created.ps1.id;

      // Wait briefly for async webhook delivery
      const waitForCount = async (count: number) => {
        for (let i = 0; i < 50; i++) {
          if (receivedWebhooks.length >= count) return;
          await new Promise((r) => setTimeout(r, 20));
        }
        throw new Error(`Expected ${count} webhooks, got ${receivedWebhooks.length}`);
      };
      await waitForCount(1);

      assert.equal(receivedWebhooks[0].contentEncoding, "aes128gcm");
      const decryptedVerify = JSON.parse(
        decryptWebPushPayload(receivedWebhooks[0].body, uaPrivate, authSecret).toString("utf8"),
      ) as { "@type": string; pushSubscriptionId: string; verificationCode: string };
      assert.equal(decryptedVerify["@type"], "PushVerification");
      assert.equal(decryptedVerify.pushSubscriptionId, subId);
      assert.ok(decryptedVerify.verificationCode.startsWith("verify-"));

      // 2. Verify PushSubscription/get omits url & keys and rejects explicit requests with forbidden (RFC 8620 §7.2.1)
      const getSubResp = await fetch(`${srv.url}/jmap`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          using: [JMAP_CORE_CAPABILITY],
          methodCalls: [
            ["PushSubscription/get", { ids: [subId] }, "g1"],
            ["PushSubscription/get", { ids: [subId], properties: ["url"] }, "g2"],
            [
              "PushSubscription/set",
              {
                create: {
                  badKey: {
                    deviceClientId: "bad-dev",
                    url: webhookUrl,
                    keys: { p256dh: "not-a-valid-p256-key", auth: "short" },
                  },
                  duplicate: {
                    deviceClientId: "ios-device-1",
                    url: webhookUrl,
                    keys: { p256dh: uaPublicB64, auth: authB64 },
                  },
                },
              },
              "badk",
            ],
          ],
        }),
      });
      const getSubJson = (await getSubResp.json()) as {
        methodResponses: Array<[string, Record<string, unknown>, string]>;
      };
      const returnedSub = (getSubJson.methodResponses[0][1].list as Array<Record<string, unknown>>)[0];
      assert.equal("url" in returnedSub, false);
      assert.equal("keys" in returnedSub, false);
      assert.equal(getSubJson.methodResponses[1][0], "error");
      assert.equal(getSubJson.methodResponses[1][1].type, "forbidden");
      assert.equal(
        (getSubJson.methodResponses[2][1].notCreated as Record<string, { type: string }>).duplicate.type,
        "alreadyExists",
      );
      assert.equal(
        (getSubJson.methodResponses[2][1].notCreated as Record<string, { type: string }>).badKey.type,
        "invalidProperties",
      );

      // 3. Activate subscription with verificationCode
      const verifyResp = await fetch(`${srv.url}/jmap`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          using: [JMAP_CORE_CAPABILITY],
          methodCalls: [
            [
              "PushSubscription/set",
              {
                update: {
                  [subId]: { verificationCode: decryptedVerify.verificationCode },
                },
              },
              "p2",
            ],
          ],
        }),
      });
      assert.equal(verifyResp.status, 200);

      // 3. Deliver email -> triggers encrypted EmailDelivery state-only push
      await fetch(`${srv.url}/__test/deliver`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ subject: "Push Notification Email" }),
      });
      await waitForCount(2);

      assert.equal(receivedWebhooks[1].contentEncoding, "aes128gcm");
      const decryptedState = JSON.parse(
        decryptWebPushPayload(receivedWebhooks[1].body, uaPrivate, authSecret).toString("utf8"),
      ) as { "@type": string; changed: Record<string, Record<string, string>> };
      assert.equal(decryptedState["@type"], "StateChange");
      assert.ok(decryptedState.changed[accountId].EmailDelivery);

      // 4. Advance clock past default 7-day expiry -> PushSubscription expires automatically
      const advResp = await fetch(`${srv.url}/__test/advanceTime?accountId=${accountId}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ seconds: 8 * 86400 }),
      });
      const advJson = (await advResp.json()) as { expiredSubscriptions: string[] };
      assert.ok(advJson.expiredSubscriptions.includes(subId));
    } finally {
      await new Promise<void>((resolve) => webhookServer.close(() => resolve()));
    }
  });

  it("verifies /img HMAC (base64url + hex) against wall-clock Date.now(), rejects bad sig/expired/SVG, and supports /unsub & tracker accounting", async () => {
    const nowSec = Math.floor(Date.now() / 1000);
    const exp = String(nowSec + 3600);
    const did = "device-test-001";
    const deviceKey = deriveDeviceKey(DEFAULT_DEVICE_MASTER_SECRET, did);

    // 1. Valid canonical base64url HMAC against local /static/safe-banner.png
    const bannerUrl = `${srv.url}/static/safe-banner.png`;
    const u = bufferToBase64url(Buffer.from(bannerUrl, "utf8"));
    const sigB64 = signProxyMessage(deviceKey, `v1|${u}|${exp}`);

    const okImg = await fetch(
      `${srv.url}/img?did=${did}&u=${u}&exp=${exp}&sig=${sigB64}&accountId=${accountId}`,
    );
    assert.equal(okImg.status, 200);
    assert.equal(okImg.headers.get("content-type"), "image/png");
    assert.equal(okImg.headers.get("x-content-type-options"), "nosniff");
    assert.equal(okImg.headers.get("content-security-policy"), "default-src 'none'; sandbox");
    const pngBytes = Buffer.from(await okImg.arrayBuffer());
    assert.equal(pngBytes[0], 0x89);
    assert.equal(pngBytes.toString("ascii", 1, 4), "PNG");

    // 2. Hex fallback signature also accepted
    const sigHex = signProxyMessageHex(deviceKey, `v1|${u}|${exp}`);
    const okHex = await fetch(
      `${srv.url}/img?did=${did}&u=${u}&exp=${exp}&sig=${sigHex}&accountId=${accountId}`,
    );
    assert.equal(okHex.status, 200);

    // 3. Invalid signature rejected with 403
    const badSig = await fetch(
      `${srv.url}/img?did=${did}&u=${u}&exp=${exp}&sig=${"a".repeat(64)}&accountId=${accountId}`,
    );
    assert.equal(badSig.status, 403);

    // 4. Expired exp rejected with 403
    const expiredExp = String(nowSec - 10);
    const expiredSig = signProxyMessage(deviceKey, `v1|${u}|${expiredExp}`);
    const expiredResp = await fetch(
      `${srv.url}/img?did=${did}&u=${u}&exp=${expiredExp}&sig=${expiredSig}&accountId=${accountId}`,
    );
    assert.equal(expiredResp.status, 403);

    // 5. Upstream SVG rejected with 415
    const svgServer = createServer((_req, res) => {
      res.writeHead(200, { "Content-Type": "image/svg+xml" });
      res.end("<svg><script>alert(1)</script></svg>");
    });
    await new Promise<void>((resolve) => svgServer.listen(0, "127.0.0.1", () => resolve()));
    const svgPort = (svgServer.address() as AddressInfo).port;
    try {
      const svgU = bufferToBase64url(Buffer.from(`http://127.0.0.1:${svgPort}/evil.svg`, "utf8"));
      const svgSig = signProxyMessage(deviceKey, `v1|${svgU}|${exp}`);
      const svgResp = await fetch(
        `${srv.url}/img?did=${did}&u=${svgU}&exp=${exp}&sig=${svgSig}&accountId=${accountId}`,
      );
      assert.equal(svgResp.status, 415);
    } finally {
      await new Promise<void>((resolve) => svgServer.close(() => resolve()));
    }

    // 6. Authenticated POST /unsub records List-Unsubscribe=One-Click
    const unsubTarget = `${srv.url}/unsub-target/swift-digest-42`;
    const unsubU = bufferToBase64url(Buffer.from(unsubTarget, "utf8"));
    const unsubSig = signProxyMessage(deviceKey, `v1|unsub|${unsubU}|${exp}`);
    const unsubResp = await fetch(
      `${srv.url}/unsub?did=${did}&u=${unsubU}&exp=${exp}&sig=${unsubSig}&accountId=${accountId}`,
      { method: "POST" },
    );
    assert.equal(unsubResp.status, 200);

    // 7. Tracker endpoint records hits
    const trackResp = await fetch(`${srv.url}/track/open/test-1?accountId=${accountId}`);
    assert.equal(trackResp.status, 200);

    const afterState = (await (
      await fetch(`${srv.url}/__test/state?accountId=${accountId}`)
    ).json()) as {
      recordedUnsubHits: Array<{ target: string; body: string }>;
      recordedTrackerHits: Array<{ path: string }>;
    };
    assert.equal(afterState.recordedUnsubHits.length, 1);
    assert.equal(afterState.recordedUnsubHits[0].body, "List-Unsubscribe=One-Click");
    assert.equal(afterState.recordedTrackerHits.length, 1);
    assert.equal(afterState.recordedTrackerHits[0].path, "/track/open/test-1");
  });
});
