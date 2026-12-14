import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { startFakeJMAPServer } from "../src/server.ts";
import type { FakeJMAPServerHandle } from "../src/server.ts";
import {
  JMAP_CONTACTS_CAPABILITY,
  JMAP_CORE_CAPABILITY,
  JMAP_MAIL_CAPABILITY,
  JMAP_SUBMISSION_CAPABILITY,
} from "../src/types.ts";

let srv: FakeJMAPServerHandle;
let accountId: string;
let token: string;

async function jmapCall(
  methodCalls: Array<[string, Record<string, unknown>, string]>,
  extraHeaders?: Record<string, string>,
): Promise<{ status: number; body: Record<string, unknown> }> {
  const resp = await fetch(`${srv.url}/jmap`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
      ...(extraHeaders ?? {}),
    },
    body: JSON.stringify({
      using: [
        JMAP_CORE_CAPABILITY,
        JMAP_MAIL_CAPABILITY,
        JMAP_SUBMISSION_CAPABILITY,
        JMAP_CONTACTS_CAPABILITY,
      ],
      methodCalls,
    }),
  });
  return { status: resp.status, body: (await resp.json()) as Record<string, unknown> };
}

describe("JMAP Core, Mail, Thread, Identity, SearchSnippet, ContactCard", () => {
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

  it("batches Email/query -> Email/get -> Thread/get using #resultReference back-references", async () => {
    const { status, body } = await jmapCall([
      [
        "Email/query",
        {
          accountId,
          filter: { inMailbox: "mb-inbox" },
          sort: [{ property: "receivedAt", isAscending: false }],
          limit: 5,
          calculateTotal: true,
        },
        "c1",
      ],
      [
        "Email/get",
        {
          accountId,
          "#ids": { resultOf: "c1", name: "Email/query", path: "/ids" },
          properties: [
            "id",
            "threadId",
            "subject",
            "keywords",
            "header:List-Unsubscribe:asURLs",
            "header:List-Unsubscribe-Post",
            "header:Authentication-Results",
            "header:DKIM-Signature",
          ],
        },
        "c2",
      ],
      [
        "Thread/get",
        {
          accountId,
          "#ids": { resultOf: "c2", name: "Email/get", path: "/list/*/threadId" },
        },
        "c3",
      ],
    ]);

    assert.equal(status, 200);
    const responses = body.methodResponses as Array<[string, Record<string, unknown>, string]>;
    assert.equal(responses.length, 3);
    assert.equal(responses[0][0], "Email/query");
    assert.equal((responses[0][1].ids as string[]).length, 5);
    assert.equal(responses[1][0], "Email/get");
    assert.equal((responses[1][1].list as unknown[]).length, 5);
    assert.equal(responses[2][0], "Thread/get");
    assert.ok((responses[2][1].list as unknown[]).length >= 1);
  });

  it("decodes DKIM & List-Unsubscribe header properties and maxBodyValueBytes truncation", async () => {
    const { body } = await jmapCall([
      [
        "Email/get",
        {
          accountId,
          ids: ["em-newsletter"],
          properties: [
            "id",
            "subject",
            "bodyValues",
            "textBody",
            "header:List-Unsubscribe:asURLs",
            "header:List-Unsubscribe-Post",
            "header:Authentication-Results",
            "header:DKIM-Signature",
          ],
          fetchTextBodyValues: true,
          maxBodyValueBytes: 20,
        },
        "g1",
      ],
    ]);

    const res = (body.methodResponses as Array<[string, { list: Array<Record<string, unknown>> }, string]>)[0][1];
    const em = res.list[0];
    const unsubUrls = em["header:List-Unsubscribe:asURLs"] as string[];
    assert.equal(unsubUrls.length, 2);
    assert.ok(unsubUrls[0].includes("/unsub-target/swift-digest-42"));
    assert.ok(unsubUrls[1].startsWith("mailto:unsub@news.fastermail.test"));
    assert.equal(em["header:List-Unsubscribe-Post"], "List-Unsubscribe=One-Click");
    assert.ok(String(em["header:Authentication-Results"]).includes("dkim=pass"));
    assert.ok(String(em["header:DKIM-Signature"]).includes("list-unsubscribe-post"));

    const bv = (em.bodyValues as Record<string, { value: string; isTruncated: boolean }>)["1"];
    assert.equal(bv.isTruncated, true);
    assert.equal(Buffer.byteLength(bv.value, "utf8"), 20);
  });

  it("enforces maxObjectsInGet, maxCallsInRequest, and maxSizeRequest limits", async () => {
    // > 50 IDs triggers requestTooLarge
    const manyIds = Array.from({ length: 51 }, (_, i) => `em-${i}`);
    const overGet = await jmapCall([["Email/get", { accountId, ids: manyIds }, "big"]]);
    assert.equal(overGet.status, 200);
    const errResp = (overGet.body.methodResponses as Array<[string, { type: string }, string]>)[0];
    assert.equal(errResp[0], "error");
    assert.equal(errResp[1].type, "requestTooLarge");

    // > 16 methodCalls triggers HTTP 400 urn:ietf:params:jmap:error:limit
    const manyCalls = Array.from({ length: 17 }, (_, i) => [
      "Identity/get",
      { accountId },
      `i${i}`,
    ]) as Array<[string, Record<string, unknown>, string]>;
    const overCalls = await jmapCall(manyCalls);
    assert.equal(overCalls.status, 400);
    assert.equal(overCalls.body.type, "urn:ietf:params:jmap:error:limit");

    // Temporarily lower maxSizeRequest and exceed it
    await fetch(`${srv.url}/__test/config?accountId=${accountId}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ maxSizeRequest: 200 }),
    });
    const overSize = await jmapCall([
      ["Email/query", { accountId, filter: { text: "x".repeat(300) } }, "sz"],
    ]);
    assert.equal(overSize.status, 400);
    assert.equal(overSize.body.type, "urn:ietf:params:jmap:error:limit");

    // Restore maxSizeRequest
    await fetch(`${srv.url}/__test/config?accountId=${accountId}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ maxSizeRequest: 10_000_000 }),
    });
  });

  it("supports Mailbox/set errors (stateMismatch, mailboxHasChild, mailboxHasEmail) and Mailbox/changes", async () => {
    const { body: mbGet } = await jmapCall([["Mailbox/get", { accountId }, "m0"]]);
    const initialState = (mbGet.methodResponses as Array<[string, { state: string }, string]>)[0][1]
      .state;

    // stateMismatch
    const mismatch = await jmapCall([
      [
        "Mailbox/set",
        { accountId, ifInState: "mailbox-s999", create: { c1: { name: "Bad" } } },
        "m1",
      ],
    ]);
    const m1 = (mismatch.body.methodResponses as Array<[string, { type: string }, string]>)[0];
    assert.equal(m1[0], "error");
    assert.equal(m1[1].type, "stateMismatch");

    // mailboxHasChild (mb-finance has child mb-finance-receipts) and mailboxHasEmail (mb-work has emails)
    const destroyErr = await jmapCall([
      [
        "Mailbox/set",
        {
          accountId,
          ifInState: initialState,
          destroy: ["mb-finance", "mb-work"],
        },
        "m2",
      ],
    ]);
    const m2 = (
      destroyErr.body.methodResponses as Array<
        [string, { notDestroyed: Record<string, { type: string }> }, string]
      >
    )[0][1];
    assert.equal(m2.notDestroyed["mb-finance"].type, "mailboxHasChild");
    assert.equal(m2.notDestroyed["mb-work"].type, "mailboxHasEmail");

    // Create + update + query + changes
    const createRes = await jmapCall([
      [
        "Mailbox/set",
        {
          accountId,
          create: {
            parentLabel: { name: "Projects", color: "#3B82F6" },
            childLabel: { name: "iOS 26", parentId: "#parentLabel" },
          },
        },
        "m3",
      ],
      ["Mailbox/changes", { accountId, sinceState: initialState }, "m4"],
    ]);
    const m3 = (
      createRes.body.methodResponses as Array<
        [string, { created: Record<string, { id: string }> }, string]
      >
    )[0][1];
    const m4 = (
      createRes.body.methodResponses as Array<[string, { created: string[] }, string]>
    )[1][1];
    assert.ok(m3.created.parentLabel.id);
    assert.ok(m3.created.childLabel.id);
    assert.equal(m4.created.length, 2);
  });

  it("supports Email/set patch paths, Email/changes, Email/queryChanges, and cannotCalculateChanges", async () => {
    const q1 = await jmapCall([
      [
        "Email/query",
        {
          accountId,
          filter: { inMailbox: "mb-inbox" },
          sort: [{ property: "receivedAt", isAscending: false }],
        },
        "q1",
      ],
      ["Email/get", { accountId, ids: ["em-fin-1"] }, "e0"],
    ]);
    const queryState = (
      q1.body.methodResponses as Array<[string, { queryState: string }, string]>
    )[0][1].queryState;
    const emailState = (q1.body.methodResponses as Array<[string, { state: string }, string]>)[1][1]
      .state;

    // Archive em-fin-1 and mark seen using JSON Pointer patch paths
    const patchRes = await jmapCall([
      [
        "Email/set",
        {
          accountId,
          update: {
            "em-fin-1": {
              "keywords/$seen": true,
              "mailboxIds/mb-inbox": null,
              "mailboxIds/mb-archive": true,
            },
          },
        },
        "u1",
      ],
      ["Email/changes", { accountId, sinceState: emailState }, "ch1"],
      [
        "Email/queryChanges",
        {
          accountId,
          filter: { inMailbox: "mb-inbox" },
          sort: [{ property: "receivedAt", isAscending: false }],
          sinceQueryState: queryState,
        },
        "qc1",
      ],
    ]);

    const ch1 = (
      patchRes.body.methodResponses as Array<[string, { updated: string[] }, string]>
    )[1][1];
    assert.deepEqual(ch1.updated, ["em-fin-1"]);

    const qc1 = (
      patchRes.body.methodResponses as Array<
        [string, { removed: string[]; added: Array<{ id: string; index: number }> }, string]
      >
    )[2][1];
    assert.ok(qc1.removed.includes("em-fin-1"));

    // Test cannotCalculateChanges on bogus state token
    const badChanges = await jmapCall([
      ["Email/changes", { accountId, sinceState: "email-s9999" }, "bad"],
    ]);
    const bad = (badChanges.body.methodResponses as Array<[string, { type: string }, string]>)[0];
    assert.equal(bad[0], "error");
    assert.equal(bad[1].type, "cannotCalculateChanges");
  });

  it("supports Email/parse, SearchSnippet/get, Identity/get, and ContactCard/get", async () => {
    const res = await jmapCall([
      [
        "Email/parse",
        { accountId, blobIds: ["blob-fixture-forwarded-message.eml", "blob-missing"] },
        "p1",
      ],
      [
        "SearchSnippet/get",
        { accountId, emailIds: ["em-proj-1"], filter: { text: "Engineering" } },
        "s1",
      ],
      ["Identity/get", { accountId }, "id1"],
      ["ContactCard/get", { accountId }, "cc1"],
    ]);

    const responses = res.body.methodResponses as Array<[string, Record<string, unknown>, string]>;

    // Email/parse
    const parsed = responses[0][1].parsed as Record<string, Record<string, unknown>>;
    assert.equal(
      parsed["blob-fixture-forwarded-message.eml"].subject,
      "Forwarded: Design Review Notes",
    );
    assert.deepEqual(responses[0][1].notFound, ["blob-missing"]);

    // SearchSnippet/get
    const snippets = responses[1][1].list as Array<{
      emailId: string;
      subject: string | null;
      preview: string | null;
    }>;
    assert.equal(snippets[0].emailId, "em-proj-1");
    assert.ok(snippets[0].preview?.includes("<mark>Engineering</mark>"));

    // Identity/get (includes exact + wildcard)
    const identities = responses[2][1].list as Array<{ email: string }>;
    assert.ok(identities.some((i) => i.email === "david@fastermail.test"));
    assert.ok(identities.some((i) => i.email === "*@fastermail.test"));

    // ContactCard/get
    const cards = responses[3][1].list as Array<{ name: { full: string } }>;
    assert.ok(cards.length >= 4);
    assert.ok(cards.some((c) => c.name.full === "Alice Chen"));
  });

  it("resumes /changes cleanly across maxChanges pages without losing changes and validates maxChanges > 0", async () => {
    const startGet = await jmapCall([["Email/get", { accountId, ids: ["em-proj-1"] }, "g0"]]);
    const startState = (
      startGet.body.methodResponses as Array<[string, { state: string }, string]>
    )[0][1].state;

    // Create 3 distinct state transitions via 3 separate deliveries
    const deliveredIds: string[] = [];
    for (let i = 1; i <= 3; i++) {
      const r = await fetch(`${srv.url}/__test/deliver?accountId=${accountId}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ subject: `Page Change ${i}` }),
      });
      const d = (await r.json()) as { emailId: string };
      deliveredIds.push(d.emailId);
    }

    // maxChanges <= 0 -> invalidArguments
    const badMax = await jmapCall([
      ["Email/changes", { accountId, sinceState: startState, maxChanges: 0 }, "bad"],
    ]);
    assert.equal(
      (badMax.body.methodResponses as Array<[string, { type: string }, string]>)[0][1].type,
      "invalidArguments",
    );

    // Page 1 with maxChanges: 2 -> returns first 2 created IDs, hasMoreChanges: true, intermediate newState
    const page1 = await jmapCall([
      ["Email/changes", { accountId, sinceState: startState, maxChanges: 2 }, "p1"],
    ]);
    const ch1 = (
      page1.body.methodResponses as Array<
        [string, { newState: string; hasMoreChanges: boolean; created: string[] }, string]
      >
    )[0][1];
    assert.equal(ch1.hasMoreChanges, true);
    assert.deepEqual(ch1.created, deliveredIds.slice(0, 2));

    // Page 2 resumes from ch1.newState -> returns the 3rd ID, hasMoreChanges: false
    const page2 = await jmapCall([
      ["Email/changes", { accountId, sinceState: ch1.newState, maxChanges: 2 }, "p2"],
    ]);
    const ch2 = (
      page2.body.methodResponses as Array<
        [string, { newState: string; hasMoreChanges: boolean; created: string[] }, string]
      >
    )[0][1];
    assert.equal(ch2.hasMoreChanges, false);
    assert.deepEqual(ch2.created, deliveredIds.slice(2));
  });

  it("HTML-escapes SearchSnippet output safely, enforces UTF-8 body truncation, mailbox cycle/immutability, and folders mode", async () => {
    // Deliver email with HTML chars + 'mark' term + multi-byte UTF-8 emoji
    const del = await fetch(`${srv.url}/__test/deliver?accountId=${accountId}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        subject: "<b>Mark & Benchmark</b>",
        textBody: "Hi 🚀🚀 mark <script>",
      }),
    });
    const { emailId } = (await del.json()) as { emailId: string };

    // SearchSnippet escapes HTML and doesn't break <mark> tags when searching "mark" + "benchmark"
    const snipRes = await jmapCall([
      [
        "SearchSnippet/get",
        { accountId, emailIds: [emailId], filter: { text: "mark benchmark" } },
        "sn",
      ],
      [
        "Email/get",
        {
          accountId,
          ids: [emailId],
          properties: ["id", "bodyValues", "textBody"],
          fetchTextBodyValues: true,
          maxBodyValueBytes: 5, // "Hi " (3 bytes) + half of 🚀 (4 bytes) -> must cut cleanly at 3 bytes
        },
        "utf8",
      ],
    ]);
    const sn = (
      snipRes.body.methodResponses as Array<
        [string, { list: Array<{ subject: string; preview: string }> }, string]
      >
    )[0][1].list[0];
    assert.equal(
      sn.subject,
      "&lt;b&gt;<mark>Mark</mark> &amp; <mark>Benchmark</mark>&lt;/b&gt;",
    );
    assert.ok(sn.preview.includes("&lt;script&gt;"));
    assert.ok(!sn.preview.includes("<script>"));

    const utf8Val = (
      snipRes.body.methodResponses as Array<
        [string, { list: Array<{ bodyValues: Record<string, { value: string; isTruncated: boolean }> }> }, string]
      >
    )[1][1].list[0].bodyValues["1"];
    assert.equal(utf8Val.isTruncated, true);
    assert.equal(utf8Val.value, "Hi ");
    assert.ok(!utf8Val.value.includes("\uFFFD"));

    // Mailbox immutable field & multi-hop cycle rejection
    const mbCycle = await jmapCall([
      [
        "Mailbox/set",
        {
          accountId,
          update: {
            "mb-finance": { parentId: "mb-finance-receipts" }, // 2-hop cycle!
            "mb-work": { totalEmails: 999 }, // immutable!
          },
        },
        "mbc",
      ],
    ]);
    const notUpd = (
      mbCycle.body.methodResponses as Array<
        [string, { notUpdated: Record<string, { type: string }> }, string]
      >
    )[0][1].notUpdated;
    assert.equal(notUpd["mb-finance"].type, "invalidProperties");
    assert.equal(notUpd["mb-work"].type, "invalidProperties");

    // Folders mode enforces tooManyMailboxes
    await fetch(`${srv.url}/__test/config?accountId=${accountId}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ mailboxMode: "folders" }),
    });
    const folderErr = await jmapCall([
      [
        "Email/set",
        {
          accountId,
          update: { [emailId]: { mailboxIds: { "mb-inbox": true, "mb-work": true } } },
        },
        "fm",
      ],
    ]);
    const fmNotUpd = (
      folderErr.body.methodResponses as Array<
        [string, { notUpdated: Record<string, { type: string }> }, string]
      >
    )[0][1].notUpdated;
    assert.equal(fmNotUpd[emailId].type, "tooManyMailboxes");

    // Restore labels mode
    await fetch(`${srv.url}/__test/config?accountId=${accountId}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ mailboxMode: "labels" }),
    });
  });
});
