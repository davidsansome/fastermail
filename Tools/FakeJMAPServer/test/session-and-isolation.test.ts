import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { dirname, join } from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { startFakeJMAPServer } from "../src/server.ts";
import {
  JMAP_CONTACTS_CAPABILITY,
  JMAP_CORE_CAPABILITY,
  JMAP_MAIL_CAPABILITY,
  JMAP_SUBMISSION_CAPABILITY,
} from "../src/types.ts";

const __dirname = dirname(fileURLToPath(import.meta.url));
const CLI_PATH = join(__dirname, "..", "src", "cli.ts");

describe("CLI, Session discovery & parallel account isolation", () => {
  it("supports --port 0 CLI startup printing LISTENING_URL and serving /.well-known/jmap", async () => {
    const child = spawn(
      process.execPath,
      ["--experimental-strip-types", CLI_PATH, "--port", "0"],
      { stdio: ["ignore", "pipe", "pipe"] },
    );

    try {
      const listeningUrl = await new Promise<string>((resolve, reject) => {
        let stdout = "";
        const timeout = setTimeout(() => {
          reject(new Error(`Timed out waiting for LISTENING_URL. stdout=${stdout}`));
        }, 5000);

        child.stdout.on("data", (chunk: Buffer) => {
          stdout += chunk.toString("utf8");
          const match = /LISTENING_URL=(http:\/\/127\.0\.0\.1:\d+)/.exec(stdout);
          if (match) {
            clearTimeout(timeout);
            resolve(match[1]);
          }
        });
        child.once("exit", (code) => {
          clearTimeout(timeout);
          reject(new Error(`CLI exited prematurely with code ${code}`));
        });
      });

      const resp = await fetch(`${listeningUrl}/.well-known/jmap`, {
        headers: { Authorization: "Bearer fake-dev-token" },
      });
      assert.equal(resp.status, 200);
      const session = (await resp.json()) as Record<string, unknown>;
      assert.equal(session.apiUrl, `${listeningUrl}/jmap`);
      assert.equal(session.uploadUrl, `${listeningUrl}/upload/{accountId}`);
      assert.ok(String(session.downloadUrl).startsWith(`${listeningUrl}/download/`));
      assert.ok(String(session.eventSourceUrl).startsWith(`${listeningUrl}/events?`));
    } finally {
      child.kill("SIGTERM");
      await new Promise<void>((resolve) => child.once("exit", () => resolve()));
    }
  });

  it("returns RFC 8620/8621/9610 session capabilities and enforces Bearer auth", async () => {
    const srv = await startFakeJMAPServer({ port: 0 });
    try {
      // Unauthorized without token
      const unauth = await fetch(`${srv.url}/.well-known/jmap`);
      assert.equal(unauth.status, 401);

      // Valid default seeded token
      const resp = await fetch(`${srv.url}/.well-known/jmap`, {
        headers: { Authorization: "Bearer fake-dev-token" },
      });
      assert.equal(resp.status, 200);
      const session = (await resp.json()) as {
        capabilities: Record<string, Record<string, unknown>>;
        primaryAccounts: Record<string, string>;
      };

      assert.equal(session.primaryAccounts[JMAP_CORE_CAPABILITY], "acc-1");
      assert.equal(session.primaryAccounts[JMAP_MAIL_CAPABILITY], "acc-1");
      assert.equal(session.primaryAccounts[JMAP_SUBMISSION_CAPABILITY], "acc-1");
      assert.equal(session.primaryAccounts[JMAP_CONTACTS_CAPABILITY], "acc-1");

      const core = session.capabilities[JMAP_CORE_CAPABILITY];
      assert.equal(core.maxObjectsInGet, 50);
      assert.equal(core.maxCallsInRequest, 16);
      assert.equal(core.maxSizeRequest, 10_000_000);

      const sub = session.capabilities[JMAP_SUBMISSION_CAPABILITY];
      assert.equal(sub.maxDelayedSend, 2_592_000);
      assert.deepEqual(sub.submissionExtensions, { FUTURERELEASE: ["for", "until"] });
    } finally {
      await srv.close();
    }
  });

  it("isolates state, fake clock, and fault injection across POST /__test/accounts", async () => {
    const srv = await startFakeJMAPServer({ port: 0 });
    try {
      const aRes = await fetch(`${srv.url}/__test/accounts`, { method: "POST" });
      assert.equal(aRes.status, 201);
      const accA = (await aRes.json()) as { accountId: string; token: string };

      const bRes = await fetch(`${srv.url}/__test/accounts`, { method: "POST" });
      assert.equal(bRes.status, 201);
      const accB = (await bRes.json()) as { accountId: string; token: string };
      assert.notEqual(accA.accountId, accB.accountId);
      assert.notEqual(accA.token, accB.token);

      // Deliver email + inject 429 failure + advance clock ONLY on accA
      await fetch(`${srv.url}/__test/deliver`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accA.token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ subject: "Only for Account A" }),
      });
      await fetch(`${srv.url}/__test/config`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accA.token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          failNextStatus: 429,
          failNextRetryAfter: 12,
          mailboxMode: "folders",
          enableContacts: false,
        }),
      });
      await fetch(`${srv.url}/__test/advanceTime`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accA.token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ seconds: 7200 }),
      });

      // Account A gets 429 with Retry-After on next JMAP call
      const a429 = await fetch(`${srv.url}/jmap`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accA.token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          using: [JMAP_CORE_CAPABILITY, JMAP_MAIL_CAPABILITY],
          methodCalls: [["Mailbox/get", { accountId: accA.accountId }, "c0"]],
        }),
      });
      assert.equal(a429.status, 429);
      assert.equal(a429.headers.get("retry-after"), "12");

      // Account B is completely unaffected (200 OK, still labels mode, still contacts enabled, no delivered email)
      const bSessionResp = await fetch(`${srv.url}/.well-known/jmap`, {
        headers: { Authorization: `Bearer ${accB.token}` },
      });
      assert.equal(bSessionResp.status, 200);
      const bSession = (await bSessionResp.json()) as {
        capabilities: Record<string, Record<string, unknown>>;
      };
      assert.equal(bSession.capabilities[JMAP_MAIL_CAPABILITY].maxMailboxesPerEmail, null);
      assert.ok(JMAP_CONTACTS_CAPABILITY in bSession.capabilities);

      const bQueryResp = await fetch(`${srv.url}/jmap`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accB.token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          using: [JMAP_CORE_CAPABILITY, JMAP_MAIL_CAPABILITY],
          methodCalls: [
            [
              "Email/query",
              { accountId: accB.accountId, filter: { subject: "Only for Account A" } },
              "q1",
            ],
          ],
        }),
      });
      const bQuery = (await bQueryResp.json()) as {
        methodResponses: Array<[string, { ids: string[] }, string]>;
      };
      assert.deepEqual(bQuery.methodResponses[0][1].ids, []);

      // Account A has contacts disabled -> ContactCard/get returns unknownMethod
      const aContactsResp = await fetch(`${srv.url}/jmap`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accA.token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          using: [JMAP_CORE_CAPABILITY],
          methodCalls: [["ContactCard/get", { accountId: accA.accountId }, "cc1"]],
        }),
      });
      const aContacts = (await aContactsResp.json()) as {
        methodResponses: Array<[string, { type: string }, string]>;
      };
      assert.equal(aContacts.methodResponses[0][0], "error");
      assert.equal(aContacts.methodResponses[0][1].type, "unknownMethod");

      // Reset accA restores seed state cleanly
      const resetResp = await fetch(`${srv.url}/__test/reset?accountId=${accA.accountId}`, {
        method: "POST",
      });
      assert.equal(resetResp.status, 200);
      const aAfterReset = await fetch(`${srv.url}/jmap`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accA.token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          using: [JMAP_CORE_CAPABILITY, JMAP_MAIL_CAPABILITY],
          methodCalls: [
            [
              "Email/query",
              { accountId: accA.accountId, filter: { subject: "Only for Account A" } },
              "q2",
            ],
          ],
        }),
      });
      const aAfterResetJson = (await aAfterReset.json()) as {
        methodResponses: Array<[string, { ids: string[] }, string]>;
      };
      assert.deepEqual(aAfterResetJson.methodResponses[0][1].ids, []);
    } finally {
      await srv.close();
    }
  });
});
