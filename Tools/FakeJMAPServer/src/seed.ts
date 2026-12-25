import type {
  ContactCard,
  EmailAddress,
  EmailBodyPart,
  EmailBodyValue,
  EmailHeader,
  EmailSubmission,
  FixtureAsset,
  Identity,
  Mailbox,
  StoredBlob,
  StoredEmail,
  Thread,
} from "./types.ts";

// Deterministic base clock: 2026-03-15T12:00:00.000Z
export const DEFAULT_SEED_TIME_MS = Date.parse("2026-03-15T12:00:00.000Z");

export interface SeedResult {
  mailboxes: Map<string, Mailbox>;
  threads: Map<string, Thread>;
  emails: Map<string, StoredEmail>;
  submissions: Map<string, EmailSubmission>;
  identities: Map<string, Identity>;
  contacts: Map<string, ContactCard>;
  blobs: Map<string, StoredBlob>;
}

function defaultRights(): Mailbox["myRights"] {
  return {
    mayReadItems: true,
    mayAddItems: true,
    mayRemoveItems: true,
    maySetSeen: true,
    maySetKeywords: true,
    mayCreateChild: true,
    mayRename: true,
    maySubmit: true,
    mayDelete: true,
  };
}

function formatAddresses(addrs: EmailAddress[] | null): string {
  if (!addrs || addrs.length === 0) return "";
  return addrs.map((a) => (a.name ? `${a.name} <${a.email}>` : a.email)).join(", ");
}

function isoHoursBefore(hours: number): string {
  return new Date(DEFAULT_SEED_TIME_MS - hours * 3600 * 1000).toISOString();
}

function isoDaysBefore(days: number): string {
  return new Date(DEFAULT_SEED_TIME_MS - days * 86400 * 1000).toISOString();
}

export interface EmailSeedSpec {
  id: string;
  threadId: string;
  mailboxIds: Record<string, boolean>;
  keywords: Record<string, boolean>;
  receivedAt: string;
  sentAt?: string;
  messageId: string;
  inReplyTo?: string[];
  references?: string[];
  from: EmailAddress[];
  to: EmailAddress[];
  cc?: EmailAddress[];
  replyTo?: EmailAddress[];
  subject: string;
  textBody?: string;
  htmlBody?: string;
  extraHeaders?: EmailHeader[];
  inlineParts?: Array<{
    fixtureKey: string;
    cid: string;
    name?: string;
  }>;
  attachments?: Array<{
    fixtureKey: string;
    name?: string;
  }>;
}

export function buildRawEml(spec: EmailSeedSpec, blobs: Map<string, StoredBlob>): Buffer {
  const boundary = `fm-bnd-${spec.id}`;
  const headers: string[] = [
    `From: ${formatAddresses(spec.from)}`,
    `To: ${formatAddresses(spec.to)}`,
  ];
  if (spec.cc && spec.cc.length > 0) {
    headers.push(`Cc: ${formatAddresses(spec.cc)}`);
  }
  if (spec.replyTo && spec.replyTo.length > 0) {
    headers.push(`Reply-To: ${formatAddresses(spec.replyTo)}`);
  }
  headers.push(
    `Date: ${new Date(spec.sentAt ?? spec.receivedAt).toUTCString()}`,
    `Subject: ${spec.subject}`,
    `Message-ID: <${spec.messageId}>`,
    "MIME-Version: 1.0",
  );
  if (spec.inReplyTo && spec.inReplyTo.length > 0) {
    headers.push(`In-Reply-To: ${spec.inReplyTo.map((m) => `<${m}>`).join(" ")}`);
  }
  if (spec.extraHeaders) {
    for (const h of spec.extraHeaders) {
      headers.push(`${h.name}: ${h.value}`);
    }
  }

  const hasParts =
    (spec.htmlBody && spec.textBody) ||
    (spec.inlineParts && spec.inlineParts.length > 0) ||
    (spec.attachments && spec.attachments.length > 0);

  if (!hasParts) {
    const isHtml = Boolean(spec.htmlBody);
    headers.push(`Content-Type: ${isHtml ? "text/html" : "text/plain"}; charset="utf-8"`);
    return Buffer.from(
      headers.join("\r\n") + "\r\n\r\n" + (spec.htmlBody ?? spec.textBody ?? ""),
      "utf8",
    );
  }

  headers.push(`Content-Type: multipart/mixed; boundary="${boundary}"`);
  const chunks: string[] = [headers.join("\r\n"), ""];

  if (spec.textBody) {
    chunks.push(
      `--${boundary}`,
      'Content-Type: text/plain; charset="utf-8"',
      "",
      spec.textBody,
    );
  }
  if (spec.htmlBody) {
    chunks.push(
      `--${boundary}`,
      'Content-Type: text/html; charset="utf-8"',
      "",
      spec.htmlBody,
    );
  }
  for (const inline of spec.inlineParts ?? []) {
    const blob = blobs.get(`blob-fixture-${inline.fixtureKey}`);
    if (blob) {
      const name = inline.name ?? blob.name;
      chunks.push(
        `--${boundary}`,
        `Content-Type: ${blob.type}; name="${name}"`,
        "Content-Transfer-Encoding: base64",
        `Content-ID: <${inline.cid}>`,
        `Content-Disposition: inline; filename="${name}"`,
        "",
        blob.data.toString("base64"),
      );
    }
  }
  for (const att of spec.attachments ?? []) {
    const blob = blobs.get(`blob-fixture-${att.fixtureKey}`);
    if (blob) {
      const name = att.name ?? blob.name;
      chunks.push(
        `--${boundary}`,
        `Content-Type: ${blob.type}; name="${name}"`,
        "Content-Transfer-Encoding: base64",
        `Content-Disposition: attachment; filename="${name}"`,
        "",
        blob.data.toString("base64"),
      );
    }
  }
  chunks.push(`--${boundary}--`, "");
  return Buffer.from(chunks.join("\r\n"), "utf8");
}

export function createStoredEmailFromSpec(
  accountId: string,
  spec: EmailSeedSpec,
  blobs: Map<string, StoredBlob>,
): StoredEmail {
  const rawEml = buildRawEml(spec, blobs);
  const emailBlobId = `blob-email-${spec.id}`;
  blobs.set(emailBlobId, {
    blobId: emailBlobId,
    accountId,
    type: "message/rfc822",
    name: `${spec.id}.eml`,
    data: rawEml,
  });

  const headers: EmailHeader[] = [
    { name: "From", value: formatAddresses(spec.from) },
    { name: "To", value: formatAddresses(spec.to) },
    { name: "Subject", value: spec.subject },
    { name: "Date", value: new Date(spec.sentAt ?? spec.receivedAt).toUTCString() },
    { name: "Message-ID", value: `<${spec.messageId}>` },
  ];
  if (spec.cc && spec.cc.length > 0) {
    headers.push({ name: "Cc", value: formatAddresses(spec.cc) });
  }
  if (spec.replyTo && spec.replyTo.length > 0) {
    headers.push({ name: "Reply-To", value: formatAddresses(spec.replyTo) });
  }
  if (spec.extraHeaders) {
    headers.push(...spec.extraHeaders);
  }

  const bodyValues: Record<string, EmailBodyValue> = {};
  const textBody: EmailBodyPart[] = [];
  const htmlBody: EmailBodyPart[] = [];
  const attachments: EmailBodyPart[] = [];
  const subParts: EmailBodyPart[] = [];

  if (spec.textBody !== undefined) {
    const textBuf = Buffer.from(spec.textBody, "utf8");
    const textBlobId = `blob-${spec.id}-text`;
    blobs.set(textBlobId, {
      blobId: textBlobId,
      accountId,
      type: "text/plain",
      name: "body.txt",
      data: textBuf,
    });
    const part: EmailBodyPart = {
      partId: "1",
      blobId: textBlobId,
      size: textBuf.length,
      headers: [{ name: "Content-Type", value: 'text/plain; charset="utf-8"' }],
      name: null,
      type: "text/plain",
      charset: "utf-8",
      disposition: null,
      cid: null,
      language: null,
      location: null,
    };
    textBody.push(part);
    subParts.push(part);
    bodyValues["1"] = {
      value: spec.textBody,
      isEncodingProblem: false,
      isTruncated: false,
    };
  }

  if (spec.htmlBody !== undefined) {
    const htmlBuf = Buffer.from(spec.htmlBody, "utf8");
    const htmlBlobId = `blob-${spec.id}-html`;
    blobs.set(htmlBlobId, {
      blobId: htmlBlobId,
      accountId,
      type: "text/html",
      name: "body.html",
      data: htmlBuf,
    });
    const partId = textBody.length > 0 ? "2" : "1";
    const part: EmailBodyPart = {
      partId,
      blobId: htmlBlobId,
      size: htmlBuf.length,
      headers: [{ name: "Content-Type", value: 'text/html; charset="utf-8"' }],
      name: null,
      type: "text/html",
      charset: "utf-8",
      disposition: null,
      cid: null,
      language: null,
      location: null,
    };
    htmlBody.push(part);
    subParts.push(part);
    bodyValues[partId] = {
      value: spec.htmlBody,
      isEncodingProblem: false,
      isTruncated: false,
    };
  }

  let nextPartNum = subParts.length + 1;
  for (const inline of spec.inlineParts ?? []) {
    const blobId = `blob-fixture-${inline.fixtureKey}`;
    const blob = blobs.get(blobId);
    if (!blob) continue;
    const part: EmailBodyPart = {
      partId: String(nextPartNum++),
      blobId,
      size: blob.data.length,
      headers: [
        { name: "Content-Type", value: `${blob.type}; name="${inline.name ?? blob.name}"` },
        { name: "Content-ID", value: `<${inline.cid}>` },
        { name: "Content-Disposition", value: `inline; filename="${inline.name ?? blob.name}"` },
      ],
      name: inline.name ?? blob.name,
      type: blob.type,
      charset: null,
      disposition: "inline",
      cid: inline.cid,
      language: null,
      location: null,
    };
    attachments.push(part);
    subParts.push(part);
  }

  for (const att of spec.attachments ?? []) {
    const blobId = `blob-fixture-${att.fixtureKey}`;
    const blob = blobs.get(blobId);
    if (!blob) continue;
    const fileName = att.name ?? blob.name;
    const part: EmailBodyPart = {
      partId: String(nextPartNum++),
      blobId,
      size: blob.data.length,
      headers: [
        { name: "Content-Type", value: `${blob.type}; name="${fileName}"` },
        { name: "Content-Disposition", value: `attachment; filename="${fileName}"` },
      ],
      name: fileName,
      type: blob.type,
      charset: null,
      disposition: "attachment",
      cid: null,
      language: null,
      location: null,
    };
    attachments.push(part);
    subParts.push(part);
  }

  const bodyStructure: EmailBodyPart =
    subParts.length === 1
      ? subParts[0]
      : {
          partId: null,
          blobId: null,
          size: rawEml.length,
          headers: [{ name: "Content-Type", value: "multipart/mixed" }],
          name: null,
          type: "multipart/mixed",
          charset: null,
          disposition: null,
          cid: null,
          language: null,
          location: null,
          subParts,
        };

  const rawPreviewSource =
    spec.textBody ??
    (spec.htmlBody ? spec.htmlBody.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim() : "");
  const preview = rawPreviewSource.slice(0, 256);

  const hasNonInlineAttachment = attachments.some((a) => a.disposition !== "inline");

  return {
    id: spec.id,
    blobId: emailBlobId,
    threadId: spec.threadId,
    mailboxIds: { ...spec.mailboxIds },
    keywords: { ...spec.keywords },
    size: rawEml.length,
    receivedAt: spec.receivedAt,
    messageId: [spec.messageId],
    inReplyTo: spec.inReplyTo ?? null,
    references: spec.references ?? null,
    sender: null,
    from: spec.from,
    to: spec.to,
    cc: spec.cc ?? null,
    bcc: null,
    replyTo: spec.replyTo ?? null,
    subject: spec.subject,
    sentAt: spec.sentAt ?? spec.receivedAt,
    hasAttachment: hasNonInlineAttachment,
    preview,
    headers,
    bodyStructure,
    bodyValues,
    textBody,
    htmlBody,
    attachments,
  };
}

export function recomputeMailboxCounts(
  mailboxes: Map<string, Mailbox>,
  emails: Map<string, StoredEmail>,
): void {
  const emailCounts = new Map<string, { total: number; unread: number }>();
  const threadSets = new Map<string, { total: Set<string>; unread: Set<string> }>();

  for (const mbId of mailboxes.keys()) {
    emailCounts.set(mbId, { total: 0, unread: 0 });
    threadSets.set(mbId, { total: new Set(), unread: new Set() });
  }

  for (const email of emails.values()) {
    const isUnread = !email.keywords["$seen"];
    for (const [mbId, present] of Object.entries(email.mailboxIds)) {
      if (!present) continue;
      const ec = emailCounts.get(mbId);
      const ts = threadSets.get(mbId);
      if (ec && ts) {
        ec.total++;
        ts.total.add(email.threadId);
        if (isUnread) {
          ec.unread++;
          ts.unread.add(email.threadId);
        }
      }
    }
  }

  for (const [mbId, mb] of mailboxes.entries()) {
    const ec = emailCounts.get(mbId)!;
    const ts = threadSets.get(mbId)!;
    mb.totalEmails = ec.total;
    mb.unreadEmails = ec.unread;
    mb.totalThreads = ts.total.size;
    mb.unreadThreads = ts.unread.size;
  }
}

export function buildSeedData(
  accountId: string,
  baseUrl: string,
  fixtures: Record<string, FixtureAsset>,
): SeedResult {
  const mailboxes = new Map<string, Mailbox>();
  const threads = new Map<string, Thread>();
  const emails = new Map<string, StoredEmail>();
  const submissions = new Map<string, EmailSubmission>();
  const identities = new Map<string, Identity>();
  const contacts = new Map<string, ContactCard>();
  const blobs = new Map<string, StoredBlob>();

  // Load all fixture binaries into account blob store
  for (const [key, asset] of Object.entries(fixtures)) {
    const blobId = `blob-fixture-${key}`;
    blobs.set(blobId, {
      blobId,
      accountId,
      type: asset.mimeType,
      name: asset.name,
      data: asset.data,
    });
  }

  // Mailboxes (system + nested colored labels)
  const mailboxDefs: Array<Partial<Mailbox> & { id: string; name: string }> = [
    { id: "mb-inbox", name: "Inbox", parentId: null, role: "inbox", sortOrder: 1, color: null },
    { id: "mb-drafts", name: "Drafts", parentId: null, role: "drafts", sortOrder: 2, color: null },
    { id: "mb-sent", name: "Sent", parentId: null, role: "sent", sortOrder: 3, color: null },
    {
      id: "mb-scheduled",
      name: "Scheduled",
      parentId: null,
      role: "scheduled",
      sortOrder: 4,
      color: null,
    },
    { id: "mb-archive", name: "Archive", parentId: null, role: "archive", sortOrder: 5, color: null },
    { id: "mb-junk", name: "Junk", parentId: null, role: "junk", sortOrder: 6, color: null },
    { id: "mb-trash", name: "Trash", parentId: null, role: "trash", sortOrder: 7, color: null },
    { id: "mb-work", name: "Work", parentId: null, role: null, sortOrder: 10, color: "#2563EB" },
    {
      id: "mb-finance",
      name: "Finance",
      parentId: null,
      role: null,
      sortOrder: 11,
      color: "#059669",
    },
    {
      id: "mb-finance-receipts",
      name: "Receipts",
      parentId: "mb-finance",
      role: null,
      sortOrder: 12,
      color: "#10B981",
    },
    { id: "mb-travel", name: "Travel", parentId: null, role: null, sortOrder: 13, color: "#D97706" },
    {
      id: "mb-newsletters",
      name: "Newsletters",
      parentId: null,
      role: null,
      sortOrder: 14,
      color: "#7C3AED",
    },
  ];

  for (const def of mailboxDefs) {
    mailboxes.set(def.id, {
      id: def.id,
      name: def.name,
      parentId: def.parentId ?? null,
      role: def.role ?? null,
      sortOrder: def.sortOrder ?? 100,
      totalEmails: 0,
      unreadEmails: 0,
      totalThreads: 0,
      unreadThreads: 0,
      myRights: defaultRights(),
      isSubscribed: true,
      color: def.color ?? null,
    });
  }

  // Identities (exact + wildcard)
  const identityDefs: Identity[] = [
    {
      id: "id-primary",
      name: "David Sansome",
      email: "david@fastermail.test",
      replyTo: null,
      bcc: null,
      textSignature: "--\nDavid Sansome",
      htmlSignature: "<p>--<br>David Sansome</p>",
      mayDelete: false,
    },
    {
      id: "id-work",
      name: "David Sansome (Work)",
      email: "work@fastermail.test",
      replyTo: [{ name: "David Work", email: "work@fastermail.test" }],
      bcc: null,
      textSignature: "--\nDavid Sansome | Engineering",
      htmlSignature: "<p>--<br>David Sansome | Engineering</p>",
      mayDelete: true,
    },
    {
      id: "id-team",
      name: "David Sansome (Team)",
      email: "team@fastermail.test",
      replyTo: [{ name: "Team Replies", email: "replies@fastermail.test" }],
      bcc: [{ name: "Team Archive", email: "archive@fastermail.test" }],
      textSignature: "",
      htmlSignature: "",
      mayDelete: true,
    },
    {
      id: "id-wildcard",
      name: "David Alias",
      email: "*@fastermail.test",
      replyTo: null,
      bcc: null,
      textSignature: "",
      htmlSignature: "",
      mayDelete: true,
    },
  ];
  for (const id of identityDefs) {
    identities.set(id.id, id);
  }

  // ContactCards (RFC 9610 / JSContact)
  const contactDefs: ContactCard[] = [
    {
      id: "cc-1",
      uid: "urn:uuid:11111111-1111-4111-8111-111111111111",
      kind: "individual",
      name: {
        full: "Alice Chen",
        components: [
          { kind: "given", value: "Alice" },
          { kind: "surname", value: "Chen" },
        ],
      },
      emails: { e1: { address: "alice@fastermail.test", contexts: { work: true } } },
      organizations: { o1: { name: "Fastermail Engineering" } },
      media: {
        m1: { "@type": "Media", kind: "photo", blobId: "blob-fixture-sample-photo.png", mediaType: "image/png" },
      },
    },
    {
      id: "cc-2",
      uid: "urn:uuid:22222222-2222-4222-8222-222222222222",
      kind: "individual",
      name: {
        full: "Bob Rivera",
        components: [
          { kind: "given", value: "Bob" },
          { kind: "surname", value: "Rivera" },
        ],
      },
      emails: { e1: { address: "bob@fastermail.test", contexts: { work: true } } },
      organizations: { o1: { name: "Fastermail Infrastructure" } },
    },
    {
      id: "cc-3",
      uid: "urn:uuid:33333333-3333-4333-8333-333333333333",
      kind: "individual",
      name: {
        full: "Carol Patel",
        components: [
          { kind: "given", value: "Carol" },
          { kind: "surname", value: "Patel" },
        ],
      },
      emails: { e1: { address: "carol@partner.test", contexts: { work: true } } },
      organizations: { o1: { name: "Partner Analytics" } },
    },
    {
      id: "cc-4",
      uid: "urn:uuid:44444444-4444-4444-8444-444444444444",
      kind: "org",
      name: { full: "Acme Billing" },
      emails: { e1: { address: "billing@acme.test", contexts: { work: true } } },
    },
    {
      id: "cc-5",
      uid: "urn:uuid:55555555-5555-4555-8555-555555555555",
      kind: "org",
      name: { full: "Weekly Swift Digest" },
      emails: { e1: { address: "digest@news.fastermail.test" } },
    },
  ];
  for (const card of contactDefs) {
    contacts.set(card.id, card);
  }

  const normalizedBase = baseUrl.replace(/\/$/, "");
  const me: EmailAddress = { name: "David Sansome", email: "david@fastermail.test" };
  const alice: EmailAddress = { name: "Alice Chen", email: "alice@fastermail.test" };
  const bob: EmailAddress = { name: "Bob Rivera", email: "bob@fastermail.test" };
  const carol: EmailAddress = { name: "Carol Patel", email: "carol@partner.test" };

  // Seed rich deterministic emails covering all test scenarios
  const emailSpecs: EmailSeedSpec[] = [
    // 1. Multi-message pinned thread (3 messages, unread latest, PDF + DOCX attachments)
    {
      id: "em-proj-1",
      threadId: "th-project",
      mailboxIds: { "mb-inbox": true, "mb-work": true },
      keywords: { $seen: true, $flagged: true },
      receivedAt: isoHoursBefore(26),
      messageId: "proj-1@fastermail.test",
      from: [alice],
      to: [me, bob],
      subject: "Q4 Architecture & Sync Spec",
      textBody:
        "Hi team,\n\nSharing the Q4 Engineering Report PDF and the JMAP Sync Spec DOCX for review before launch.",
      htmlBody:
        "<html><body><p>Hi team,</p><p>Sharing the <strong>Q4 Engineering Report</strong> PDF and the <em>JMAP Sync Spec</em> DOCX for review before launch.</p></body></html>",
      attachments: [
        { fixtureKey: "sample-report.pdf" },
        { fixtureKey: "sample-spec.docx" },
      ],
    },
    {
      id: "em-proj-2",
      threadId: "th-project",
      mailboxIds: { "mb-sent": true, "mb-work": true },
      keywords: { $seen: true, $flagged: true },
      receivedAt: isoHoursBefore(20),
      messageId: "proj-2@fastermail.test",
      inReplyTo: ["proj-1@fastermail.test"],
      references: ["proj-1@fastermail.test"],
      from: [me],
      to: [alice, bob],
      subject: "Re: Q4 Architecture & Sync Spec",
      textBody:
        "Looks super clean! Let's make sure FUTURERELEASE undo send is tested against commit-then-drop.",
    },
    {
      id: "em-proj-3",
      threadId: "th-project",
      mailboxIds: { "mb-inbox": true, "mb-work": true },
      keywords: { $flagged: true }, // unread + pinned
      receivedAt: isoHoursBefore(2),
      messageId: "proj-3@fastermail.test",
      inReplyTo: ["proj-2@fastermail.test"],
      references: ["proj-1@fastermail.test", "proj-2@fastermail.test"],
      from: [bob],
      to: [me, alice],
      subject: "Re: Q4 Architecture & Sync Spec",
      textBody:
        "Confirmed — commit-then-drop fault injection is wired up and idempotency tests pass.",
    },

    // 2. Unread Finance thread with XLS + XLSX multi-sheet attachments
    {
      id: "em-fin-1",
      threadId: "th-finance",
      mailboxIds: { "mb-inbox": true, "mb-finance": true, "mb-finance-receipts": true },
      keywords: {}, // unread
      receivedAt: isoHoursBefore(4),
      messageId: "fin-1@acme.test",
      from: [{ name: "Acme Billing", email: "billing@acme.test" }],
      to: [me],
      subject: "Q1 Budget & Financial Worksheets",
      textBody:
        "Attached are the multi-sheet Q1 budget (.xls) and updated financial metrics (.xlsx).",
      attachments: [
        { fixtureKey: "sample-budget.xls" },
        { fixtureKey: "sample-financials.xlsx" },
      ],
    },
    {
      id: "em-fin-2",
      threadId: "th-finance",
      mailboxIds: { "mb-inbox": true, "mb-finance": true, "mb-finance-receipts": true },
      keywords: {}, // unread
      receivedAt: isoHoursBefore(3),
      messageId: "fin-2@acme.test",
      inReplyTo: ["fin-1@acme.test"],
      references: ["fin-1@acme.test"],
      from: [{ name: "Acme Billing", email: "billing@acme.test" }],
      to: [me],
      subject: "Re: Q1 Budget & Financial Worksheets",
      textBody: "Quick reminder: please approve the Cloud infrastructure line item by Friday.",
    },

    // 3. Dark-mode CSS HTML email
    {
      id: "em-darkmode",
      threadId: "th-darkmode",
      mailboxIds: { "mb-inbox": true },
      keywords: { $seen: true },
      receivedAt: isoHoursBefore(6),
      messageId: "darkmode@fastermail.test",
      from: [alice],
      to: [me],
      subject: "Dark Mode Ready Design Preview",
      textBody: "This email includes native @media (prefers-color-scheme: dark) styling.",
      htmlBody: `<!doctype html>
<html>
<head>
<style>
  body { background: #ffffff; color: #111827; font-family: -apple-system, sans-serif; }
  .card { background: #f3f4f6; border-radius: 12px; padding: 16px; }
  @media (prefers-color-scheme: dark) {
    body { background: #111318; color: #f3f4f6; }
    .card { background: #1f2430; }
  }
</style>
</head>
<body>
  <div class="card">
    <h1>Dark Mode Native Email</h1>
    <p>Fastermail detects our dark-mode media query and preserves author intent.</p>
  </div>
</body>
</html>`,
    },

    // 4. Light-only HTML email (no dark-mode media query)
    {
      id: "em-lightonly",
      threadId: "th-lightonly",
      mailboxIds: { "mb-inbox": true },
      keywords: { $seen: true },
      receivedAt: isoHoursBefore(8),
      messageId: "lightonly@partner.test",
      from: [carol],
      to: [me],
      subject: "Light-Only Marketing Template",
      textBody: "This email defines only light colors without prefers-color-scheme: dark.",
      htmlBody: `<!doctype html>
<html>
<body style="background-color: #ffffff; color: #222222; font-family: Georgia, serif;">
  <table width="100%" bgcolor="#ffffff">
    <tr><td style="padding: 20px; background: #fafafa; color: #1a1a1a;">
      <h2>Light-Only Newsletter</h2>
      <p>Should adapt cleanly in Dark Mode unless Force Light Mode is toggled.</p>
    </td></tr>
  </table>
</body>
</html>`,
    },

    // 5. Tracker-heavy HTML email (known tracker domains + 1x1 + display:none + safe local /static/ image)
    {
      id: "em-trackers",
      threadId: "th-trackers",
      mailboxIds: { "mb-inbox": true, "mb-newsletters": true },
      keywords: {}, // unread
      receivedAt: isoHoursBefore(10),
      messageId: "trackers@marketing.test",
      from: [{ name: "Promo Engine", email: "deals@marketing.test" }],
      to: [me],
      subject: "Spring Deals (Tracker Protection Test)",
      textBody: "View our spring banner. Trackers in the HTML version should be stripped.",
      htmlBody: `<!doctype html>
<html>
<body>
  <h2>Spring Deals</h2>
  <p>Here is a legitimate local banner image that should render through the safe proxy:</p>
  <p><img src="${normalizedBase}/static/safe-banner.png" width="120" height="40" alt="Safe Banner"/></p>
  <img src="https://u12345.ct.sendgrid.net/wf/open?upn=spy-token-1" width="1" height="1" alt=""/>
  <img src="https://email.mailchimpapp.com/track/open.php?u=abc&id=123" width="1" height="1" alt=""/>
  <img src="https://track.hubspot.com/__ptq.gif?id=999" style="display:none" alt=""/>
  <img src="${normalizedBase}/track/open/em-trackers" width="1" height="1" style="visibility:hidden" alt=""/>
  <img src="${normalizedBase}/static/pixel.png" width="1" height="1" style="opacity:0" alt=""/>
</body>
</html>`,
    },

    // 6. Inline cid: image email + legacy .doc + .png attachment
    {
      id: "em-inline-cid",
      threadId: "th-inline-cid",
      mailboxIds: { "mb-inbox": true, "mb-work": true },
      keywords: { $seen: true },
      receivedAt: isoHoursBefore(12),
      messageId: "inline-cid@fastermail.test",
      from: [alice],
      to: [me],
      subject: "Brand Badge (Inline CID) & Legacy Memo",
      textBody: "See inline logo and attached sample-memo.doc + sample-photo.png.",
      htmlBody:
        '<html><body><p>Our brand badge renders offline via <code>cid:</code>:</p><p><img src="cid:logo@fastermail.test" width="48" height="48" alt="Fastermail Logo"/></p><p>Also attached: legacy memo (.doc) and sample photo (.png).</p></body></html>',
      inlineParts: [{ fixtureKey: "inline-logo.png", cid: "logo@fastermail.test" }],
      attachments: [
        { fixtureKey: "sample-memo.doc" },
        { fixtureKey: "sample-photo.png" },
      ],
    },

    // 7. DKIM-verified One-Click Unsubscribe newsletter
    {
      id: "em-newsletter",
      threadId: "th-newsletter",
      mailboxIds: { "mb-inbox": true, "mb-newsletters": true },
      keywords: { $seen: true },
      receivedAt: isoHoursBefore(15),
      messageId: "newsletter-42@news.fastermail.test",
      from: [{ name: "Weekly Swift Digest", email: "digest@news.fastermail.test" }],
      to: [me],
      subject: "Weekly Swift 6 & iOS 26 Digest #42",
      textBody:
        "This week in Swift 6: structured concurrency, GRDB 7, and zero-copy MIME parsing.",
      htmlBody:
        "<html><body><h2>Weekly Swift 6 &amp; iOS 26 Digest #42</h2><p>Structured concurrency, GRDB 7, and zero-copy MIME parsing.</p></body></html>",
      extraHeaders: [
        {
          name: "List-Unsubscribe",
          value: `<${normalizedBase}/unsub-target/swift-digest-42>, <mailto:unsub@news.fastermail.test?subject=unsubscribe>`,
        },
        {
          name: "List-Unsubscribe-Post",
          value: "List-Unsubscribe=One-Click",
        },
        {
          name: "Authentication-Results",
          value:
            "mx.messagingengine.com; dkim=pass header.d=news.fastermail.test header.s=fm1; spf=pass",
        },
        {
          name: "DKIM-Signature",
          value:
            "v=1; a=rsa-sha256; c=relaxed/relaxed; d=news.fastermail.test; s=fm1; h=from:to:subject:date:list-unsubscribe:list-unsubscribe-post; bh=47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=; b=FakeValidSignaturePayload==",
        },
      ],
    },

    // 8. Nested .eml + QuickLook remote-image leak .docx test email
    {
      id: "em-eml-attachments",
      threadId: "th-eml-attachments",
      mailboxIds: { "mb-inbox": true, "mb-work": true },
      keywords: {}, // unread
      receivedAt: isoHoursBefore(18),
      messageId: "eml-attachments@fastermail.test",
      from: [bob],
      to: [me],
      subject: "Nested EML & QuickLook Leak Test Attachments",
      textBody:
        "Attached: nested-outer.eml (contains inner .eml with embedded PDF + cid: PNG), forwarded-message.eml, and remote-image-leak.docx.",
      attachments: [
        { fixtureKey: "nested-outer.eml" },
        { fixtureKey: "forwarded-message.eml" },
        { fixtureKey: "remote-image-leak.docx" },
      ],
    },

    // 9. Older > 90 days threads (one in Inbox, one in Archive + Travel)
    {
      id: "em-old-inbox",
      threadId: "th-old-inbox",
      mailboxIds: { "mb-inbox": true },
      keywords: { $seen: true },
      receivedAt: isoDaysBefore(120),
      messageId: "old-inbox@fastermail.test",
      from: [alice],
      to: [me],
      subject: "Historical Thread (120 Days Ago)",
      textBody: "This message is older than the 90-day eager sync window.",
    },
    {
      id: "em-old-travel",
      threadId: "th-old-travel",
      mailboxIds: { "mb-archive": true, "mb-travel": true },
      keywords: { $seen: true },
      receivedAt: isoDaysBefore(140),
      messageId: "old-travel@airline.test",
      from: [{ name: "Travel Desk", email: "itinerary@travel.test" }],
      to: [me],
      subject: "Flight Confirmation SFO -> LHR (140 Days Ago)",
      textBody: "Your archived travel confirmation from 140 days ago.",
    },

    // 10. Spam message in Junk
    {
      id: "em-spam-1",
      threadId: "th-spam",
      mailboxIds: { "mb-junk": true },
      keywords: {},
      receivedAt: isoHoursBefore(5),
      messageId: "spam-1@shady.invalid",
      from: [{ name: "Prize Center", email: "winner@shady.invalid" }],
      to: [me],
      subject: "URGENT: Claim Your Unclaimed Prize Now!!!",
      textBody: "This message belongs in Junk and must not pollute Inbox or Smart Views.",
    },

    // 11. Trashed email in Trash
    {
      id: "em-trash-1",
      threadId: "th-trash",
      mailboxIds: { "mb-trash": true },
      keywords: { $seen: true },
      receivedAt: isoHoursBefore(30),
      messageId: "trash-1@fastermail.test",
      from: [carol],
      to: [me],
      subject: "Old Deleted Notice",
      textBody: "This message is in Trash.",
    },

    // 12. Draft email in Drafts
    {
      id: "em-draft-1",
      threadId: "th-draft",
      mailboxIds: { "mb-drafts": true },
      keywords: { $draft: true, $seen: true },
      receivedAt: isoHoursBefore(1),
      messageId: "draft-1@fastermail.test",
      from: [me],
      to: [alice],
      subject: "Draft: Release Checklist",
      textBody: "- Verify offline queue\n- Check dark mode toggle\n- Test undo send",
    },

    // 13. Sent email in Sent
    {
      id: "em-sent-1",
      threadId: "th-sent",
      mailboxIds: { "mb-sent": true },
      keywords: { $seen: true },
      receivedAt: isoHoursBefore(14),
      messageId: "sent-1@fastermail.test",
      from: [me],
      to: [carol],
      subject: "Re: Partnership Timeline",
      textBody: "Thanks Carol, Tuesday afternoon works well for us.",
    },

    // 14. Scheduled email in Scheduled + matching pending EmailSubmission
    {
      id: "em-scheduled-1",
      threadId: "th-scheduled",
      mailboxIds: { "mb-scheduled": true },
      keywords: { $seen: true },
      receivedAt: isoHoursBefore(0.5),
      messageId: "scheduled-1@fastermail.test",
      from: [me],
      to: [alice],
      subject: "Scheduled Monday Standup Notes",
      textBody: "Scheduled to send in 1 hour via FUTURERELEASE.",
    },
  ];

  for (const spec of emailSpecs) {
    const stored = createStoredEmailFromSpec(accountId, spec, blobs);
    emails.set(stored.id, stored);

    let thread = threads.get(stored.threadId);
    if (!thread) {
      thread = { id: stored.threadId, emailIds: [] };
      threads.set(stored.threadId, thread);
    }
    thread.emailIds.push(stored.id);
  }

  // Sort emailIds inside each thread chronologically
  for (const thread of threads.values()) {
    thread.emailIds.sort((a, b) => {
      const ea = emails.get(a)!;
      const eb = emails.get(b)!;
      return Date.parse(ea.receivedAt) - Date.parse(eb.receivedAt);
    });
  }

  // Seed a pending scheduled submission (1 hour from DEFAULT_SEED_TIME_MS)
  const scheduledSendAt = new Date(DEFAULT_SEED_TIME_MS + 3600 * 1000).toISOString();
  submissions.set("sub-scheduled-1", {
    id: "sub-scheduled-1",
    identityId: "id-primary",
    emailId: "em-scheduled-1",
    threadId: "th-scheduled",
    envelope: {
      mailFrom: {
        email: "david@fastermail.test",
        parameters: { HOLDUNTIL: scheduledSendAt },
      },
      rcptTo: [{ email: "alice@fastermail.test", parameters: null }],
    },
    sendAt: scheduledSendAt,
    undoStatus: "pending",
    deliveryStatus: null,
    dsnBlobIds: [],
    mdnBlobIds: [],
  });

  recomputeMailboxCounts(mailboxes, emails);

  return {
    mailboxes,
    threads,
    emails,
    submissions,
    identities,
    contacts,
    blobs,
  };
}
