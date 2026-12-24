import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { startFakeJMAPServer } from "../src/server.ts";
import type { FakeJMAPServerHandle } from "../src/server.ts";
import {
  JMAP_CORE_CAPABILITY,
  JMAP_MAIL_CAPABILITY,
  JMAP_SUBMISSION_CAPABILITY,
} from "../src/types.ts";

let srv: FakeJMAPServerHandle;
let accountId: string;
let token: string;

async function jmap(
  methodCalls: Array<[string, Record<string, unknown>, string]>,
): Promise<Array<[string, Record<string, unknown>, string]>> {
  const resp = await fetch(`${srv.url}/jmap`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      using: [JMAP_CORE_CAPABILITY, JMAP_MAIL_CAPABILITY, JMAP_SUBMISSION_CAPABILITY],
      methodCalls,
    }),
  });
  assert.equal(resp.status, 200);
  const json = (await resp.json()) as {
    methodResponses: Array<[string, Record<string, unknown>, string]>;
  };
  return json.methodResponses;
}

describe("EmailSubmission (strict envelope, FUTURERELEASE, cannotUnsend) & commitThenDrop", () => {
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

  it("STRICTLY rejects explicit envelope with missing or empty rcptTo and enforces forbiddenFrom", async () => {
    const responses = await jmap([
      [
        "Email/set",
        {
          accountId,
          create: {
            d1: {
              mailboxIds: { "mb-drafts": true },
              keywords: { $draft: true },
              from: [{ name: "David", email: "david@fastermail.test" }],
              to: [{ name: "Alice", email: "alice@fastermail.test" }],
              subject: "Envelope validation test",
              bodyValues: { b1: { value: "Hello" } },
              textBody: [{ partId: "b1", type: "text/plain" }],
            },
          },
        },
        "e1",
      ],
      [
        "EmailSubmission/set",
        {
          accountId,
          create: {
            missingRcpt: {
              identityId: "id-primary",
              emailId: "#d1",
              envelope: {
                mailFrom: { email: "david@fastermail.test", parameters: { HOLDFOR: "10" } },
              },
            },
            emptyRcpt: {
              identityId: "id-primary",
              emailId: "#d1",
              envelope: {
                mailFrom: { email: "david@fastermail.test", parameters: { HOLDFOR: "10" } },
                rcptTo: [],
              },
            },
            wrongFrom: {
              identityId: "id-primary",
              emailId: "#d1",
              envelope: {
                mailFrom: { email: "spoofed@evil.invalid", parameters: null },
                rcptTo: [{ email: "alice@fastermail.test", parameters: null }],
              },
            },
          },
        },
        "s1",
      ],
    ]);

    const notCreated = responses[1][1].notCreated as Record<string, { type: string }>;
    assert.equal(notCreated.missingRcpt.type, "invalidProperties");
    assert.equal(notCreated.emptyRcpt.type, "invalidProperties");
    assert.equal(notCreated.wrongFrom.type, "forbiddenFrom");
  });

  it("deletes and adds identities as another client would", async () => {
    const change = (body: Record<string, unknown>) =>
      fetch(`${srv.url}/__test/identities`, {
        method: "POST",
        headers: { Authorization: `Bearer ${token}` },
        body: JSON.stringify(body),
      });
    const [[, before]] = await jmap([["Identity/get", { accountId }, "i0"]]);
    const put = [{ id: "id-new", email: "team@fastermail.test" }];
    assert.equal((await change({ destroy: ["id-team"], put, silent: true })).status, 200);

    const [[, changes], [, got]] = await jmap([
      ["Identity/changes", { accountId, sinceState: before.state }, "i1"],
      ["Identity/get", { accountId, ids: ["id-team", "id-new"] }, "i2"],
    ]);
    assert.deepEqual(changes.created, ["id-new"]);
    assert.deepEqual(changes.destroyed, ["id-team"]);
    assert.deepEqual(got.notFound, ["id-team"]);
  });

  it("supports HOLDFOR cancel before expiry, wildcard identity, and onSuccessUpdateEmail", async () => {
    const responses = await jmap([
      [
        "Email/set",
        {
          accountId,
          create: {
            d2: {
              mailboxIds: { "mb-drafts": true },
              keywords: { $draft: true },
              from: [{ name: "Alias", email: "shopping+ios@fastermail.test" }],
              to: [{ name: "Alice", email: "alice@fastermail.test" }],
              subject: "Undo Send Test",
              bodyValues: { b1: { value: "Oops forgot attachment" } },
              textBody: [{ partId: "b1", type: "text/plain" }],
            },
          },
        },
        "e1",
      ],
      [
        "EmailSubmission/set",
        {
          accountId,
          create: {
            sub1: {
              identityId: "id-wildcard",
              emailId: "#d2",
              envelope: {
                mailFrom: {
                  email: "shopping+ios@fastermail.test",
                  parameters: { HOLDFOR: "15" },
                },
                rcptTo: [{ email: "alice@fastermail.test", parameters: null }],
              },
            },
          },
          onSuccessUpdateEmail: {
            "#sub1": {
              "mailboxIds/mb-drafts": null,
              "mailboxIds/mb-sent": true,
              "keywords/$draft": null,
              "keywords/$seen": true,
            },
          },
        },
        "s1",
      ],
    ]);

    const emailId = (responses[0][1].created as Record<string, { id: string }>).d2.id;
    const subCreated = (
      responses[1][1].created as Record<string, { id: string; undoStatus: string }>
    ).sub1;
    assert.equal(subCreated.undoStatus, "pending");

    // Verify implicit Email/set response with same callId "s1" (RFC 8621 §7.5)
    assert.equal(responses.length, 3);
    assert.equal(responses[2][0], "Email/set");
    assert.equal(responses[2][2], "s1");

    // Verify onSuccessUpdateEmail moved the email to Sent and cleared $draft
    const emailCheck = await jmap([["Email/get", { accountId, ids: [emailId] }, "g1"]]);
    const em = (emailCheck[0][1].list as Array<{ mailboxIds: Record<string, boolean>; keywords: Record<string, boolean> }>)[0];
    assert.equal(em.mailboxIds["mb-sent"], true);
    assert.equal(em.mailboxIds["mb-drafts"], undefined);
    assert.equal(em.keywords["$draft"], undefined);

    // Advance 5 seconds (still inside 15s hold window) -> cancel succeeds AND onSuccessUpdateEmail restores to Drafts!
    await fetch(`${srv.url}/__test/advanceTime?accountId=${accountId}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ seconds: 5 }),
    });

    const cancelRes = await jmap([
      [
        "EmailSubmission/set",
        {
          accountId,
          update: { [subCreated.id]: { undoStatus: "canceled" } },
          onSuccessUpdateEmail: {
            [subCreated.id]: {
              "mailboxIds/mb-sent": null,
              "mailboxIds/mb-drafts": true,
              "keywords/$draft": true,
            },
          },
        },
        "c1",
      ],
      ["EmailSubmission/get", { accountId, ids: [subCreated.id] }, "g2"],
      ["Email/get", { accountId, ids: [emailId] }, "g3"],
    ]);
    assert.ok((cancelRes[0][1].updated as Record<string, unknown>)[subCreated.id] === null);
    // Implicit Email/set response straight after EmailSubmission/set with callId "c1"
    assert.equal(cancelRes[1][0], "Email/set");
    assert.equal(cancelRes[1][2], "c1");
    assert.equal(
      (cancelRes[2][1].list as Array<{ undoStatus: string }>)[0].undoStatus,
      "canceled",
    );
    const restored = (
      cancelRes[3][1].list as Array<{ mailboxIds: Record<string, boolean>; keywords: Record<string, boolean> }>
    )[0];
    assert.equal(restored.mailboxIds["mb-drafts"], true);
    assert.equal(restored.mailboxIds["mb-sent"], undefined);
    assert.equal(restored.keywords["$draft"], true);
  });

  it("finalizes HOLDFOR/HOLDUNTIL via /__test/advanceTime and rejects late undo with cannotUnsend", async () => {
    const createRes = await jmap([
      [
        "Email/set",
        {
          accountId,
          create: {
            d3: {
              mailboxIds: { "mb-scheduled": true },
              from: [{ name: "David", email: "david@fastermail.test" }],
              to: [{ name: "Bob", email: "bob@fastermail.test" }],
              subject: "Scheduled Send Test",
              bodyValues: { b1: { value: "Deliver in 30s" } },
              textBody: [{ partId: "b1", type: "text/plain" }],
            },
          },
        },
        "e1",
      ],
      [
        "EmailSubmission/set",
        {
          accountId,
          create: {
            subHold: {
              identityId: "id-primary",
              emailId: "#d3",
              envelope: {
                mailFrom: {
                  email: "david@fastermail.test",
                  parameters: { HOLDFOR: "30" },
                },
                rcptTo: [{ email: "bob@fastermail.test", parameters: null }],
              },
            },
          },
        },
        "s1",
      ],
    ]);

    const subId = (createRes[1][1].created as Record<string, { id: string }>).subHold.id;

    // Advance fake clock past 30s
    const advResp = await fetch(`${srv.url}/__test/advanceTime?accountId=${accountId}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ seconds: 35 }),
    });
    const advJson = (await advResp.json()) as { finalizedSubmissions: string[] };
    assert.ok(advJson.finalizedSubmissions.includes(subId));

    // Trying to undo now MUST fail with cannotUnsend
    const lateCancel = await jmap([
      ["EmailSubmission/set", { accountId, update: { [subId]: { undoStatus: "canceled" } } }, "u1"],
      ["EmailSubmission/get", { accountId, ids: [subId] }, "g1"],
    ]);
    const notUpdated = lateCancel[0][1].notUpdated as Record<string, { type: string }>;
    assert.equal(notUpdated[subId].type, "cannotUnsend");
    assert.equal((lateCancel[1][1].list as Array<{ undoStatus: string }>)[0].undoStatus, "final");
  });

  it("commitThenDrop commits the JMAP /set mutation then destroys the socket with no HTTP reply", async () => {
    // Enable commitThenDrop fault injection
    await fetch(`${srv.url}/__test/config?accountId=${accountId}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ commitThenDrop: true }),
    });

    // Mark em-proj-3 as $seen -> server commits mutation, then drops socket!
    await assert.rejects(
      fetch(`${srv.url}/jmap`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          using: [JMAP_CORE_CAPABILITY, JMAP_MAIL_CAPABILITY],
          methodCalls: [
            [
              "Email/set",
              {
                accountId,
                update: {
                  "em-proj-3": { "keywords/$seen": true },
                },
              },
              "drop1",
            ],
          ],
        }),
      }),
    );

    // Next request succeeds normally AND proves the mutation WAS committed server-side!
    const verify = await jmap([["Email/get", { accountId, ids: ["em-proj-3"] }, "v1"]]);
    const em = (verify[0][1].list as Array<{ keywords: Record<string, boolean> }>)[0];
    assert.equal(em.keywords["$seen"], true);
  });
});
