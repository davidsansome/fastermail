import { beforeAll, describe, expect, it } from "vitest";
import { utf8Encode } from "../src/crypto.js";
import { handleRequest } from "../src/index.js";
import { SlidingWindowRateLimiter } from "../src/ssrf.js";
import { createTestEnv, generateTestP256KeyPair } from "./helpers/mockDO.js";

const DEV_HEADERS = {
  "content-type": "application/json",
  "x-dev-attest-bypass": "local-dev-bypass-secret",
};
const TOKEN = "fmu1-secret-test-token";
const DEVICE_ID = "device-inbox-1";
const CREDENTIALS = { accountId: "u1", token: TOKEN };

interface FakeEmail {
  mailbox: string;
  draft?: boolean;
}

/** Minimal Fastmail: the Email state is the number of emails created so far. */
class FakeFastmail {
  emails: FakeEmail[] = [];
  requests: { url: string; authorization: string | null; body: string }[] = [];
  failWith?: () => Response | Promise<Response>;
  /** Hides new mail from this many requests, like a delivery that is not visible yet. */
  staleRequests = 0;
  pageSize = Infinity;

  async handle(url: string, init: RequestInit): Promise<Response> {
    const body = init.body as string;
    this.requests.push({
      url,
      authorization: new Headers(init.headers).get("authorization"),
      body,
    });
    if (this.failWith) return this.failWith();

    const calls = JSON.parse(body).methodCalls as [string, any, string][];
    let created: number[] = [];
    const methodResponses = calls.map(([name, args, id]) => {
      if (name === "Email/changes") {
        const since = Number(args.sinceState);
        const visible = this.staleRequests-- > 0 ? since : this.emails.length;
        const end = Math.min(visible, since + this.pageSize);
        created = this.emails.map((_, i) => i).slice(since, end);
        return [name, { newState: String(end), hasMoreChanges: end < visible }, id];
      }
      if (name === "Email/get") {
        const list = (args.ids ? [] : created).map((i) => ({
          id: `e${i}`,
          mailboxIds: { [this.emails[i]!.mailbox]: true },
          keywords: this.emails[i]!.draft ? { $draft: true } : {},
        }));
        return [name, { state: String(this.emails.length), list }, id];
      }
      return [name, { ids: ["inbox"] }, id];
    });
    return Response.json({ methodResponses });
  }
}

describe("Inbox check before alerting", () => {
  let apnsKeyPem: string;
  beforeAll(async () => {
    apnsKeyPem = (await generateTestP256KeyPair()).pkcs8Pem;
  });

  async function setUp(options: { fastmail?: unknown; beforeActivate?: (f: FakeFastmail) => void } = {}) {
    const fastmail = new FakeFastmail();
    const clock = { now: 1_700_000_000_000 };
    const apns = { count: 0, status: 200 };
    const { env, pushChannels } = createTestEnv({
      apnsPrivateKeyPem: apnsKeyPem,
      nowFn: () => clock.now,
      fetchFn: async (input, init) => {
        const url = String(input);
        if (url.startsWith("https://api.fastmail.com/")) return fastmail.handle(url, init!);
        apns.count += 1;
        return new Response(apns.status === 200 ? null : "{}", { status: apns.status });
      },
    });
    const post = (path: string, body: unknown) =>
      handleRequest(
        new Request(`https://push.fastermail.test${path}`, {
          method: "POST",
          headers: DEV_HEADERS,
          body: JSON.stringify(body),
        }),
        env,
        undefined,
        { registerRateLimiter: new SlidingWindowRateLimiter() },
      );

    const registered = await post("/push/register", {
      deviceId: DEVICE_ID,
      deviceToken: "ab".repeat(32),
      apnsEnvironment: "sandbox",
      fastmail: "fastmail" in options ? options.fastmail : CREDENTIALS,
    });
    const registerText = await registered.text();
    const { channelId } = JSON.parse(registerText) as { channelId: string };
    options.beforeActivate?.(fastmail);
    if (registered.ok) {
      expect((await post("/push/activate", { channelId, deviceId: DEVICE_ID })).status).toBe(200);
    }

    const alert = async () => {
      const res = await handleRequest(
        new Request(`https://push.fastermail.test/push/alert/${channelId}`, {
          method: "POST",
          body: utf8Encode("opaque"),
        }),
        env,
      );
      const body = (await res.json()) as { inboxCheck?: string };
      return { status: res.status, inboxCheck: body.inboxCheck };
    };
    const storage = () => pushChannels.getInstance(channelId)!.state.storage.data;
    const deliver = (mailbox: string) => fastmail.emails.push({ mailbox });
    return { env, fastmail, clock, apns, registered, registerText, channelId, alert, storage, deliver };
  }

  it("alerts for Inbox mail and stays silent for mail filed elsewhere", async () => {
    const t = await setUp();
    t.deliver("inbox");
    expect(await t.alert()).toEqual({ status: 200, inboxCheck: "inbox" });
    t.deliver("archive");
    expect(await t.alert()).toEqual({ status: 200, inboxCheck: "notInbox" });
    expect(t.apns.count).toBe(1);
    t.deliver("inbox");
    expect((await t.alert()).inboxCheck).toBe("inbox");
    expect(t.apns.count).toBe(2);
  });

  it("does not count silent alerts towards the alert rate limit", async () => {
    const t = await setUp();
    for (let i = 0; i < 15; i++) {
      t.deliver("spam");
      expect((await t.alert()).status).toBe(200);
    }
    t.deliver("inbox");
    expect((await t.alert()).status).toBe(200);
    expect(t.apns.count).toBe(1);
  });

  it("sends one alert when concurrent alerts report the same mail", async () => {
    const t = await setUp();
    t.deliver("inbox");
    t.deliver("inbox");
    const results = await Promise.all([t.alert(), t.alert()]);
    expect(results.map((r) => r.inboxCheck).sort()).toEqual(["alreadyChecked", "inbox"]);
    expect(t.apns.count).toBe(1);
  });

  it("looks again when Fastmail does not list the new mail yet", async () => {
    const t = await setUp();
    t.deliver("archive");
    t.fastmail.staleRequests = 1;
    expect((await t.alert()).inboxCheck).toBe("notInbox");
  });

  it("alerts when it cannot find the mail the push was about", async () => {
    const t = await setUp();
    expect((await t.alert()).inboxCheck).toBe("nothingNew");
    expect(t.apns.count).toBe(1);
  });

  it("ignores drafts and follows several pages of changes", async () => {
    const t = await setUp();
    t.fastmail.pageSize = 1;
    t.fastmail.emails.push({ mailbox: "inbox", draft: true });
    t.deliver("archive");
    expect((await t.alert()).inboxCheck).toBe("notInbox");
    t.deliver("archive");
    t.deliver("inbox");
    expect((await t.alert()).inboxCheck).toBe("inbox");
  });

  it("alerts when Fastmail fails, then catches up", async () => {
    const t = await setUp();
    const failures: [string, () => Response | Promise<Response>][] = [
      ["http401", () => new Response(null, { status: 401 })],
      ["http302", () => new Response(null, { status: 302, headers: { location: "https://x.test" } })],
      ["requestFailed", () => Promise.reject(new Error(`boom ${TOKEN}`))],
      ["requestFailed", () => new Response("not json")],
      ["badResponse", () => Response.json({ methodResponses: [] })],
      ["timeout", () => Promise.reject(new DOMException("slow", "TimeoutError"))],
    ];
    for (const [reason, failWith] of failures) {
      t.fastmail.failWith = failWith;
      expect(await t.alert()).toEqual({ status: 200, inboxCheck: reason });
    }
    expect(t.apns.count).toBe(failures.length);
    t.fastmail.failWith = undefined;
    t.deliver("archive");
    expect((await t.alert()).inboxCheck).toBe("notInbox");
  });

  it("starts over when Fastmail can no longer list the changes", async () => {
    const t = await setUp();
    let first = true;
    t.fastmail.failWith = () => {
      if (first) {
        first = false;
        return Response.json({
          methodResponses: [["error", { type: "cannotCalculateChanges" }, "changes"]],
        });
      }
      t.fastmail.failWith = undefined;
      return Response.json({ methodResponses: [["Email/get", { state: "0", list: [] }, "get"]] });
    };
    expect((await t.alert()).inboxCheck).toBe("cannotCalculateChanges");
    t.deliver("archive");
    expect((await t.alert()).inboxCheck).toBe("notInbox");
  });

  it("still activates when the first Fastmail request fails", async () => {
    const t = await setUp({
      beforeActivate: (f) => (f.failWith = () => new Response(null, { status: 500 })),
    });
    t.fastmail.failWith = undefined;
    expect((await t.alert()).inboxCheck).toBe("noBaseline");
    t.deliver("archive");
    expect((await t.alert()).inboxCheck).toBe("notInbox");
  });

  it("alerts later for Inbox mail whose alert did not get through", async () => {
    const t = await setUp();
    t.apns.status = 500;
    t.deliver("inbox");
    expect((await t.alert()).status).toBeGreaterThanOrEqual(500);
    t.apns.status = 200;
    t.deliver("archive");
    expect(await t.alert()).toEqual({ status: 200, inboxCheck: "owed" });
    t.deliver("archive");
    expect((await t.alert()).inboxCheck).toBe("notInbox");
  });

  it("alerts for everything without credentials and rejects malformed ones", async () => {
    const t = await setUp({ fastmail: undefined });
    expect((await t.alert()).inboxCheck).toBe("off");
    expect(t.apns.count).toBe(1);
    expect(t.fastmail.requests).toHaveLength(0);

    for (const fastmail of [null, "x", { accountId: "u1" }, { accountId: "u1", token: "a\nb" }]) {
      const bad = await setUp({ fastmail });
      expect(bad.registered.status).toBe(400);
    }
  });

  it("keeps the token encrypted, sends it only to Fastmail, asks for no content, and deletes it", async () => {
    const t = await setUp();
    t.deliver("inbox");
    await t.alert();

    const stored = JSON.stringify([...t.storage()]);
    expect(stored).toContain("ciphertextBase64");
    expect(stored).not.toContain(TOKEN);
    expect(stored).not.toContain(btoa(TOKEN));
    expect(t.registerText).not.toContain(TOKEN);
    const status = await handleRequest(
      new Request(`https://push.fastermail.test/push/status/${t.channelId}`, {
        headers: DEV_HEADERS,
      }),
      t.env,
    );
    expect(await status.text()).not.toContain(TOKEN);

    expect(t.fastmail.requests.length).toBeGreaterThan(0);
    for (const request of t.fastmail.requests) {
      expect(request.url).toBe("https://api.fastmail.com/jmap/api/");
      expect(request.authorization).toBe(`Bearer ${TOKEN}`);
      expect(request.body).not.toMatch(/subject|from|preview|bodyValues/);
    }

    const deleted = await handleRequest(
      new Request(`https://push.fastermail.test/push/channel/${t.channelId}`, {
        method: "DELETE",
        headers: DEV_HEADERS,
      }),
      t.env,
    );
    expect(deleted.status).toBe(200);
    expect(t.storage().size).toBe(0);
  });

  it("does not bring back a channel deleted during the check", async () => {
    const t = await setUp();
    t.deliver("inbox");
    t.fastmail.failWith = async () => {
      t.fastmail.failWith = undefined;
      await handleRequest(
        new Request(`https://push.fastermail.test/push/channel/${t.channelId}`, {
          method: "DELETE",
          headers: DEV_HEADERS,
        }),
        t.env,
      );
      return t.fastmail.handle("https://api.fastmail.com/jmap/api/", {
        body: t.fastmail.requests.at(-1)!.body,
      });
    };
    expect((await t.alert()).status).toBe(410);
    expect(t.storage().size).toBe(0);
    expect(t.apns.count).toBe(0);
  });
});
