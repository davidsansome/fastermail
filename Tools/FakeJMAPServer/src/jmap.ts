import { randomBytes } from "node:crypto";
import { createStoredEmailFromSpec } from "./seed.ts";
import type { EmailSeedSpec } from "./seed.ts";
import type { AccountStore } from "./store.ts";
import {
  JMAP_CONTACTS_CAPABILITY,
  JMAP_CORE_CAPABILITY,
  JMAP_MAIL_CAPABILITY,
  JMAP_SUBMISSION_CAPABILITY,
} from "./types.ts";
import type {
  EmailAddress,
  EmailBodyPart,
  EmailBodyValue,
  EmailHeader,
  EmailSubmission,
  Envelope,
  Invocation,
  JMAPDataType,
  JMAPRequest,
  JMAPResponse,
  Mailbox,
  PushSubscription,
  SetError,
  StoredEmail,
} from "./types.ts";
import { validateWebPushKeys } from "./webpush.ts";

const MAX_QUERY_SNAPSHOTS = 200;
const FORBIDDEN_PATCH_KEYS = new Set(["__proto__", "constructor", "prototype"]);
const MUTABLE_MAILBOX_PROPERTIES = new Set([
  "name",
  "parentId",
  "sortOrder",
  "isSubscribed",
  "color",
]);

function isPlainObject(val: unknown): val is Record<string, unknown> {
  return val !== null && typeof val === "object" && !Array.isArray(val);
}

interface QuerySnapshot {
  filterKey: string;
  ids: string[];
}

// Per-account map of queryState -> ordered email IDs for exact Email/queryChanges
const querySnapshots = new WeakMap<AccountStore, Map<string, QuerySnapshot>>();

function getAccountSnapshots(store: AccountStore): Map<string, QuerySnapshot> {
  let map = querySnapshots.get(store);
  if (!map) {
    map = new Map();
    querySnapshots.set(store, map);
  }
  return map;
}

function storeQuerySnapshot(
  store: AccountStore,
  key: string,
  snapshot: QuerySnapshot,
): void {
  const map = getAccountSnapshots(store);
  if (map.has(key)) {
    map.delete(key);
  }
  map.set(key, snapshot);
  while (map.size > MAX_QUERY_SNAPSHOTS) {
    const oldestKey = map.keys().next().value;
    if (oldestKey !== undefined) {
      map.delete(oldestKey);
    } else {
      break;
    }
  }
}

function unescapeJsonPointerSegment(seg: string): string {
  return seg.replace(/~1/g, "/").replace(/~0/g, "~");
}

function resolveJsonPointer(root: unknown, pointer: string): { ok: boolean; value: unknown } {
  if (pointer === "" || pointer === "/") {
    return { ok: true, value: root };
  }
  if (!pointer.startsWith("/")) {
    return { ok: false, value: undefined };
  }
  const segments = pointer.slice(1).split("/").map(unescapeJsonPointerSegment);

  function walk(current: unknown, idx: number): { ok: boolean; value: unknown } {
    if (idx >= segments.length) {
      return { ok: true, value: current };
    }
    const seg = segments[idx];
    if (seg === "*") {
      if (!Array.isArray(current)) {
        return { ok: false, value: undefined };
      }
      const results: unknown[] = [];
      for (const item of current) {
        const sub = walk(item, idx + 1);
        if (!sub.ok) return { ok: false, value: undefined };
        if (Array.isArray(sub.value)) {
          results.push(...sub.value);
        } else {
          results.push(sub.value);
        }
      }
      return { ok: true, value: results };
    }

    if (Array.isArray(current)) {
      const numIdx = Number(seg);
      if (!Number.isInteger(numIdx) || numIdx < 0 || numIdx >= current.length) {
        return { ok: false, value: undefined };
      }
      return walk(current[numIdx], idx + 1);
    }

    if (current !== null && typeof current === "object") {
      const rec = current as Record<string, unknown>;
      if (!(seg in rec)) {
        return { ok: false, value: undefined };
      }
      return walk(rec[seg], idx + 1);
    }

    return { ok: false, value: undefined };
  }

  return walk(root, 0);
}

function resolveBackReferences(
  args: Record<string, unknown>,
  previousResponses: Invocation[],
): { ok: true; resolved: Record<string, unknown> } | { ok: false; description: string } {
  const resolved: Record<string, unknown> = {};
  for (const [key, val] of Object.entries(args)) {
    if (!key.startsWith("#")) {
      resolved[key] = val;
      continue;
    }
    const targetProp = key.slice(1);
    if (targetProp in args) {
      return {
        ok: false,
        description: `Both ${targetProp} and #${targetProp} provided`,
      };
    }
    if (val === null || typeof val !== "object" || Array.isArray(val)) {
      return { ok: false, description: `Invalid result reference for #${targetProp}` };
    }
    const ref = val as Record<string, unknown>;
    if (
      typeof ref.resultOf !== "string" ||
      typeof ref.name !== "string" ||
      typeof ref.path !== "string"
    ) {
      return { ok: false, description: `Malformed result reference for #${targetProp}` };
    }

    const prev = previousResponses.find((r) => r[2] === ref.resultOf);
    if (!prev) {
      return { ok: false, description: `No previous response for callId ${ref.resultOf}` };
    }
    if (prev[0] === "error" || prev[0] !== ref.name) {
      return {
        ok: false,
        description: `Previous response ${ref.resultOf} had name ${prev[0]}, expected ${ref.name}`,
      };
    }
    const ptr = resolveJsonPointer(prev[1], ref.path);
    if (!ptr.ok) {
      return {
        ok: false,
        description: `Could not resolve pointer ${ref.path} on ${ref.resultOf}`,
      };
    }
    resolved[targetProp] = ptr.value;
  }
  return { ok: true, resolved };
}

function resolveCreationId(id: string, createdIds: Record<string, string>): string {
  if (id.startsWith("#")) {
    const mapped = createdIds[id.slice(1)];
    if (mapped) return mapped;
  }
  return id;
}

function resolveCreationIdList(
  ids: unknown,
  createdIds: Record<string, string>,
): string[] | null {
  if (!Array.isArray(ids)) return null;
  return ids.map((id) => (typeof id === "string" ? resolveCreationId(id, createdIds) : String(id)));
}

function applyPatchObject(
  target: Record<string, unknown>,
  patch: Record<string, unknown>,
  createdIds: Record<string, string>,
  resolveKeyMapFields: Set<string>,
): void {
  for (const [rawPath, value] of Object.entries(patch)) {
    if (!rawPath.includes("/")) {
      if (FORBIDDEN_PATCH_KEYS.has(rawPath)) continue;
      if (resolveKeyMapFields.has(rawPath) && isPlainObject(value)) {
        const mapped: Record<string, unknown> = {};
        for (const [k, v] of Object.entries(value)) {
          if (FORBIDDEN_PATCH_KEYS.has(k)) continue;
          mapped[resolveCreationId(k, createdIds)] = v;
        }
        target[rawPath] = mapped;
      } else if (typeof value === "string" && (rawPath === "parentId" || rawPath === "emailId")) {
        target[rawPath] = resolveCreationId(value, createdIds);
      } else {
        target[rawPath] = value;
      }
      continue;
    }

    const parts = rawPath.split("/").map(unescapeJsonPointerSegment);
    if (parts.some((p) => FORBIDDEN_PATCH_KEYS.has(p))) continue;
    let cursor: Record<string, unknown> = target;
    for (let i = 0; i < parts.length - 1; i++) {
      const seg = parts[i];
      if (!isPlainObject(cursor[seg])) {
        cursor[seg] = {};
      }
      cursor = cursor[seg] as Record<string, unknown>;
    }
    const lastSeg = resolveKeyMapFields.has(parts[0])
      ? resolveCreationId(parts[parts.length - 1], createdIds)
      : parts[parts.length - 1];
    if (FORBIDDEN_PATCH_KEYS.has(lastSeg)) continue;
    if (value === null) {
      delete cursor[lastSeg];
    } else {
      cursor[lastSeg] = value;
    }
  }
}

function projectProperties<T extends Record<string, unknown>>(
  obj: T,
  properties: string[] | null | undefined,
): Record<string, unknown> {
  if (!properties) return { ...obj };
  const out: Record<string, unknown> = { id: obj.id };
  for (const prop of properties) {
    if (prop in obj) {
      out[prop] = obj[prop];
    }
  }
  return out;
}

function identityMatchesAddress(identityEmail: string, candidateEmail: string): boolean {
  const idLower = identityEmail.trim().toLowerCase();
  const candLower = candidateEmail.trim().toLowerCase();
  if (idLower === candLower) return true;
  if (idLower.startsWith("*@")) {
    const domain = idLower.slice(1); // "@domain"
    return candLower.endsWith(domain) && candLower.length > domain.length;
  }
  return false;
}

function computeChanges(
  store: AccountStore,
  type: JMAPDataType,
  sinceState: string,
  maxChanges: unknown,
):
  | {
      ok: true;
      accountId: string;
      oldState: string;
      newState: string;
      hasMoreChanges: boolean;
      created: string[];
      updated: string[];
      destroyed: string[];
    }
  | { ok: false; error: { type: string; description: string } } {
  let maxLimit: number | null = null;
  if (maxChanges !== null && maxChanges !== undefined) {
    if (typeof maxChanges !== "number" || !Number.isInteger(maxChanges) || maxChanges <= 0) {
      return {
        ok: false,
        error: {
          type: "invalidArguments",
          description: "maxChanges must be a positive integer",
        },
      };
    }
    maxLimit = maxChanges;
  }

  if (store.config.cannotCalculateChangesTypes.includes(type)) {
    return {
      ok: false,
      error: {
        type: "cannotCalculateChanges",
        description: `Injected cannotCalculateChanges for ${type}`,
      },
    };
  }
  const parsed = store.parseStateToken(type, sinceState);
  const current = store.states[type];
  if (parsed === null || parsed > current) {
    return {
      ok: false,
      error: {
        type: "cannotCalculateChanges",
        description: `Unknown or expired state token: ${sinceState}`,
      },
    };
  }
  if (parsed === current) {
    return {
      ok: true,
      accountId: store.accountId,
      oldState: sinceState,
      newState: store.stateToken(type),
      hasMoreChanges: false,
      created: [],
      updated: [],
      destroyed: [],
    };
  }

  const created = new Set<string>();
  const updated = new Set<string>();
  const destroyed = new Set<string>();
  let lastIncludedState = parsed;
  let hasMoreChanges = false;

  const relevantEntries = store.changeLogs[type].filter((entry) => entry.state > parsed);
  for (const entry of relevantEntries) {
    const nextCreated = new Set(created);
    const nextUpdated = new Set(updated);
    const nextDestroyed = new Set(destroyed);

    for (const id of entry.created) {
      nextDestroyed.delete(id);
      nextCreated.add(id);
    }
    for (const id of entry.updated) {
      if (!nextCreated.has(id) && !nextDestroyed.has(id)) {
        nextUpdated.add(id);
      }
    }
    for (const id of entry.destroyed) {
      if (nextCreated.has(id)) {
        nextCreated.delete(id);
      } else {
        nextUpdated.delete(id);
        nextDestroyed.add(id);
      }
    }

    const candidateTotal = nextCreated.size + nextUpdated.size + nextDestroyed.size;
    if (maxLimit !== null && candidateTotal > maxLimit) {
      if (lastIncludedState === parsed) {
        return {
          ok: false,
          error: {
            type: "cannotCalculateChanges",
            description: `Single state transition (${candidateTotal} changes) exceeds maxChanges (${maxLimit})`,
          },
        };
      }
      hasMoreChanges = true;
      break;
    }

    created.clear();
    for (const id of nextCreated) created.add(id);
    updated.clear();
    for (const id of nextUpdated) updated.add(id);
    destroyed.clear();
    for (const id of nextDestroyed) destroyed.add(id);
    lastIncludedState = entry.state;
  }

  return {
    ok: true,
    accountId: store.accountId,
    oldState: sinceState,
    newState: store.stateTokenFor(type, lastIncludedState),
    hasMoreChanges,
    created: [...created],
    updated: [...updated],
    destroyed: [...destroyed],
  };
}

function getHeaderValue(email: StoredEmail, prop: string): unknown {
  // Format: header:<Name>[:asURLs|:asText|:asAddresses|:asMessageIds|:asDate][:all]
  const raw = prop.slice("header:".length);
  const parts = raw.split(":");
  const headerName = parts[0].toLowerCase();
  const modifiers = parts.slice(1);
  const isAll = modifiers.includes("all");
  const form = modifiers.find((p) => p.startsWith("as")) ?? "asRaw";

  const matching = email.headers
    .filter((h) => h.name.toLowerCase() === headerName)
    .map((h) => h.value);

  const transform = (val: string): unknown => {
    switch (form) {
      case "asURLs": {
        const urls: string[] = [];
        const regex = /<([^>]+)>/g;
        let match: RegExpExecArray | null;
        while ((match = regex.exec(val)) !== null) {
          urls.push(match[1].trim());
        }
        return urls.length > 0 ? urls : null;
      }
      case "asText":
        return val.trim();
      case "asMessageIds": {
        const ids: string[] = [];
        const regex = /<([^>]+)>/g;
        let match: RegExpExecArray | null;
        while ((match = regex.exec(val)) !== null) {
          ids.push(match[1].trim());
        }
        return ids.length > 0 ? ids : null;
      }
      case "asAddresses": {
        return val
          .split(",")
          .map((part) => parseSingleAddress(part.trim()))
          .filter((a): a is EmailAddress => a !== null);
      }
      case "asDate": {
        const ts = Date.parse(val);
        return Number.isNaN(ts) ? null : new Date(ts).toISOString();
      }
      default:
        return val;
    }
  };

  if (isAll) {
    return matching.map(transform);
  }
  if (matching.length === 0) return null;
  return transform(matching[0]);
}

function parseSingleAddress(input: string): EmailAddress | null {
  if (!input) return null;
  const angleMatch = /^(.*?)<([^>]+)>$/.exec(input);
  if (angleMatch) {
    const rawName = angleMatch[1].trim().replace(/^"|"$/g, "");
    return { name: rawName || null, email: angleMatch[2].trim() };
  }
  if (input.includes("@")) {
    return { name: null, email: input.trim() };
  }
  return null;
}

function formatEmailForGet(
  email: StoredEmail,
  args: Record<string, unknown>,
): Record<string, unknown> {
  const properties = Array.isArray(args.properties)
    ? (args.properties as string[])
    : null;
  const fetchText = Boolean(args.fetchTextBodyValues);
  const fetchHtml = Boolean(args.fetchHTMLBodyValues);
  const fetchAll = Boolean(args.fetchAllBodyValues);
  const maxBodyValueBytes =
    typeof args.maxBodyValueBytes === "number" && args.maxBodyValueBytes > 0
      ? args.maxBodyValueBytes
      : null;

  const bodyValues: Record<string, EmailBodyValue> = {};
  const includePartIds = new Set<string>();
  if (fetchAll) {
    for (const partId of Object.keys(email.bodyValues)) {
      includePartIds.add(partId);
    }
  } else {
    if (fetchText) {
      for (const p of email.textBody) {
        if (p.partId) includePartIds.add(p.partId);
      }
    }
    if (fetchHtml) {
      for (const p of email.htmlBody) {
        if (p.partId) includePartIds.add(p.partId);
      }
    }
  }

  for (const partId of includePartIds) {
    const bv = email.bodyValues[partId];
    if (!bv) continue;
    const rawBuf = Buffer.from(bv.value, "utf8");
    if (maxBodyValueBytes !== null && rawBuf.length > maxBodyValueBytes) {
      // RFC 8621 §4.1.4: NEVER split a multi-byte UTF-8 code point
      let cut = maxBodyValueBytes;
      while (cut > 0 && (rawBuf[cut] & 0xc0) === 0x80) {
        cut--;
      }
      const truncated = rawBuf.subarray(0, cut).toString("utf8");
      bodyValues[partId] = {
        value: truncated,
        isEncodingProblem: bv.isEncodingProblem,
        isTruncated: true,
      };
    } else {
      bodyValues[partId] = { ...bv };
    }
  }

  const fullObj: Record<string, unknown> = {
    id: email.id,
    blobId: email.blobId,
    threadId: email.threadId,
    mailboxIds: { ...email.mailboxIds },
    keywords: { ...email.keywords },
    size: email.size,
    receivedAt: email.receivedAt,
    messageId: email.messageId,
    inReplyTo: email.inReplyTo,
    references: email.references,
    sender: email.sender,
    from: email.from,
    to: email.to,
    cc: email.cc,
    bcc: email.bcc,
    replyTo: email.replyTo,
    subject: email.subject,
    sentAt: email.sentAt,
    hasAttachment: email.hasAttachment,
    preview: email.preview,
    headers: email.headers,
    bodyStructure: email.bodyStructure,
    bodyValues,
    textBody: email.textBody,
    htmlBody: email.htmlBody,
    attachments: email.attachments,
  };

  if (!properties) {
    return fullObj;
  }

  const out: Record<string, unknown> = { id: email.id };
  for (const prop of properties) {
    if (prop.startsWith("header:")) {
      out[prop] = getHeaderValue(email, prop);
    } else if (prop in fullObj) {
      out[prop] = fullObj[prop];
    }
  }
  return out;
}

function addressesContain(addrs: EmailAddress[] | null, needle: string): boolean {
  if (!addrs) return false;
  const q = needle.toLowerCase();
  return addrs.some(
    (a) =>
      a.email.toLowerCase().includes(q) || (a.name !== null && a.name.toLowerCase().includes(q)),
  );
}

function emailAllText(email: StoredEmail): string {
  const parts: string[] = [
    email.subject ?? "",
    email.preview,
    ...(email.from ?? []).map((a) => `${a.name ?? ""} ${a.email}`),
    ...(email.to ?? []).map((a) => `${a.name ?? ""} ${a.email}`),
    ...Object.values(email.bodyValues).map((bv) => bv.value),
  ];
  return parts.join(" ").toLowerCase();
}

function matchesEmailFilter(
  store: AccountStore,
  email: StoredEmail,
  filter: Record<string, unknown> | null | undefined,
): boolean {
  if (!filter || Object.keys(filter).length === 0) return true;

  if (typeof filter.operator === "string" && Array.isArray(filter.conditions)) {
    const conds = filter.conditions as Array<Record<string, unknown>>;
    if (filter.operator === "AND") {
      return conds.every((c) => matchesEmailFilter(store, email, c));
    }
    if (filter.operator === "OR") {
      return conds.some((c) => matchesEmailFilter(store, email, c));
    }
    if (filter.operator === "NOT") {
      return !conds.some((c) => matchesEmailFilter(store, email, c));
    }
  }

  if (typeof filter.inMailbox === "string") {
    if (!email.mailboxIds[filter.inMailbox]) return false;
  }
  if (Array.isArray(filter.inMailboxOtherThan)) {
    const excluded = new Set(filter.inMailboxOtherThan as string[]);
    const hasOther = Object.entries(email.mailboxIds).some(
      ([mbId, present]) => present && !excluded.has(mbId),
    );
    if (!hasOther) return false;
  }
  if (typeof filter.before === "string") {
    if (Date.parse(email.receivedAt) >= Date.parse(filter.before)) return false;
  }
  if (typeof filter.after === "string") {
    if (Date.parse(email.receivedAt) < Date.parse(filter.after)) return false;
  }
  if (typeof filter.minSize === "number" && email.size < filter.minSize) return false;
  if (typeof filter.maxSize === "number" && email.size >= filter.maxSize) return false;

  if (typeof filter.hasKeyword === "string" && !email.keywords[filter.hasKeyword]) return false;
  if (typeof filter.notKeyword === "string" && email.keywords[filter.notKeyword]) return false;

  if (
    typeof filter.allInThreadHaveKeyword === "string" ||
    typeof filter.someInThreadHaveKeyword === "string" ||
    typeof filter.noneInThreadHaveKeyword === "string"
  ) {
    const thread = store.threads.get(email.threadId);
    const threadEmails = (thread?.emailIds ?? [email.id])
      .map((id) => store.emails.get(id))
      .filter((e): e is StoredEmail => Boolean(e));

    if (typeof filter.allInThreadHaveKeyword === "string") {
      const kw = filter.allInThreadHaveKeyword;
      if (!threadEmails.every((e) => Boolean(e.keywords[kw]))) return false;
    }
    if (typeof filter.someInThreadHaveKeyword === "string") {
      const kw = filter.someInThreadHaveKeyword;
      if (!threadEmails.some((e) => Boolean(e.keywords[kw]))) return false;
    }
    if (typeof filter.noneInThreadHaveKeyword === "string") {
      const kw = filter.noneInThreadHaveKeyword;
      if (threadEmails.some((e) => Boolean(e.keywords[kw]))) return false;
    }
  }

  if (typeof filter.hasAttachment === "boolean") {
    if (email.hasAttachment !== filter.hasAttachment) return false;
  }
  if (typeof filter.from === "string" && !addressesContain(email.from, filter.from)) return false;
  if (typeof filter.to === "string" && !addressesContain(email.to, filter.to)) return false;
  if (typeof filter.cc === "string" && !addressesContain(email.cc, filter.cc)) return false;
  if (typeof filter.bcc === "string" && !addressesContain(email.bcc, filter.bcc)) return false;
  if (typeof filter.subject === "string") {
    if (!(email.subject ?? "").toLowerCase().includes(filter.subject.toLowerCase())) return false;
  }
  if (typeof filter.body === "string") {
    const bodyText = Object.values(email.bodyValues)
      .map((bv) => bv.value)
      .join(" ")
      .toLowerCase();
    if (!bodyText.includes(filter.body.toLowerCase())) return false;
  }
  if (typeof filter.text === "string") {
    if (!emailAllText(email).includes(filter.text.toLowerCase())) return false;
  }
  if (Array.isArray(filter.header) && filter.header.length >= 1) {
    const hName = String(filter.header[0]).toLowerCase();
    const hVal = filter.header.length >= 2 ? String(filter.header[1]).toLowerCase() : null;
    const matched = email.headers.some(
      (h) =>
        h.name.toLowerCase() === hName &&
        (hVal === null || h.value.toLowerCase().includes(hVal)),
    );
    if (!matched) return false;
  }

  return true;
}

function queryEmailsOrdered(
  store: AccountStore,
  filter: Record<string, unknown> | null | undefined,
  sort: Array<{ property: string; isAscending?: boolean }> | null | undefined,
  collapseThreads: boolean,
): string[] {
  const matched = [...store.emails.values()].filter((e) => matchesEmailFilter(store, e, filter));
  const comparators =
    sort && sort.length > 0 ? sort : [{ property: "receivedAt", isAscending: false }];

  matched.sort((a, b) => {
    for (const comp of comparators) {
      const asc = comp.isAscending !== false;
      let cmp = 0;
      switch (comp.property) {
        case "receivedAt":
          cmp = Date.parse(a.receivedAt) - Date.parse(b.receivedAt);
          break;
        case "sentAt":
          cmp = Date.parse(a.sentAt ?? a.receivedAt) - Date.parse(b.sentAt ?? b.receivedAt);
          break;
        case "size":
          cmp = a.size - b.size;
          break;
        case "subject":
          cmp = (a.subject ?? "").localeCompare(b.subject ?? "");
          break;
        case "from":
          cmp = (a.from?.[0]?.email ?? "").localeCompare(b.from?.[0]?.email ?? "");
          break;
        case "to":
          cmp = (a.to?.[0]?.email ?? "").localeCompare(b.to?.[0]?.email ?? "");
          break;
        default:
          cmp = 0;
      }
      if (cmp !== 0) return asc ? cmp : -cmp;
    }
    return a.id.localeCompare(b.id);
  });

  if (!collapseThreads) {
    return matched.map((e) => e.id);
  }
  const seenThreads = new Set<string>();
  const collapsed: string[] = [];
  for (const e of matched) {
    if (seenThreads.has(e.threadId)) continue;
    seenThreads.add(e.threadId);
    collapsed.push(e.id);
  }
  return collapsed;
}

function parseRawRfc5322Blob(rawBuf: Buffer, blobId: string): Record<string, unknown> {
  const text = rawBuf.toString("utf8");
  const sepIdx = text.indexOf("\r\n\r\n");
  const lfSepIdx = sepIdx === -1 ? text.indexOf("\n\n") : sepIdx;
  const headerBlock = lfSepIdx === -1 ? text : text.slice(0, lfSepIdx);
  const bodyBlock =
    lfSepIdx === -1 ? "" : text.slice(lfSepIdx + (sepIdx !== -1 ? 4 : 2));

  // Unfold folded headers
  const rawLines = headerBlock.replace(/\r\n/g, "\n").split("\n");
  const headers: EmailHeader[] = [];
  for (const line of rawLines) {
    if ((line.startsWith(" ") || line.startsWith("\t")) && headers.length > 0) {
      headers[headers.length - 1].value += " " + line.trim();
    } else {
      const colon = line.indexOf(":");
      if (colon > 0) {
        headers.push({
          name: line.slice(0, colon).trim(),
          value: line.slice(colon + 1).trim(),
        });
      }
    }
  }

  const findHeader = (name: string): string | null =>
    headers.find((h) => h.name.toLowerCase() === name.toLowerCase())?.value ?? null;

  const parseAddrList = (val: string | null): EmailAddress[] | null => {
    if (!val) return null;
    const list = val
      .split(",")
      .map((s) => parseSingleAddress(s.trim()))
      .filter((a): a is EmailAddress => a !== null);
    return list.length > 0 ? list : null;
  };

  const contentType = findHeader("Content-Type") ?? "text/plain; charset=utf-8";
  const boundaryMatch = /boundary="?([^";\s]+)"?/i.exec(contentType);

  const textBody: EmailBodyPart[] = [];
  const htmlBody: EmailBodyPart[] = [];
  const attachments: EmailBodyPart[] = [];
  const bodyValues: Record<string, EmailBodyValue> = {};

  if (boundaryMatch) {
    const boundary = boundaryMatch[1];
    const sections = bodyBlock.split(`--${boundary}`);
    let partIdx = 1;
    for (const section of sections.slice(1)) {
      if (section.startsWith("--")) break;
      const trimmed = section.replace(/^\r?\n/, "");
      const pSep = trimmed.indexOf("\r\n\r\n");
      const pLfSep = pSep === -1 ? trimmed.indexOf("\n\n") : pSep;
      if (pLfSep === -1) continue;
      const pHeadersStr = trimmed.slice(0, pLfSep);
      const pBody = trimmed
        .slice(pLfSep + (pSep !== -1 ? 4 : 2))
        .replace(/\r?\n$/, "");
      const pCtMatch = /content-type:\s*([^;\r\n]+)/i.exec(pHeadersStr);
      const pType = (pCtMatch?.[1] ?? "text/plain").trim().toLowerCase();
      const pDispMatch = /content-disposition:\s*([^;\r\n]+)/i.exec(pHeadersStr);
      const pDisp = pDispMatch ? pDispMatch[1].trim().toLowerCase() : null;
      const pNameMatch = /(?:filename|name)="?([^";\r\n]+)"?/i.exec(pHeadersStr);
      const pCidMatch = /content-id:\s*<([^>]+)>/i.exec(pHeadersStr);

      const partId = String(partIdx++);
      const part: EmailBodyPart = {
        partId,
        blobId: `${blobId}-part-${partId}`,
        size: Buffer.byteLength(pBody, "utf8"),
        headers: [],
        name: pNameMatch?.[1] ?? null,
        type: pType,
        charset: "utf-8",
        disposition: pDisp,
        cid: pCidMatch?.[1] ?? null,
        language: null,
        location: null,
      };
      if (pType === "text/plain" && pDisp !== "attachment") {
        textBody.push(part);
        bodyValues[partId] = { value: pBody, isEncodingProblem: false, isTruncated: false };
      } else if (pType === "text/html" && pDisp !== "attachment") {
        htmlBody.push(part);
        bodyValues[partId] = { value: pBody, isEncodingProblem: false, isTruncated: false };
      } else {
        attachments.push(part);
      }
    }
  } else {
    const mimeType = contentType.split(";")[0].trim().toLowerCase();
    const part: EmailBodyPart = {
      partId: "1",
      blobId,
      size: Buffer.byteLength(bodyBlock, "utf8"),
      headers: [],
      name: null,
      type: mimeType,
      charset: "utf-8",
      disposition: null,
      cid: null,
      language: null,
      location: null,
    };
    if (mimeType === "text/html") {
      htmlBody.push(part);
    } else {
      textBody.push(part);
    }
    bodyValues["1"] = { value: bodyBlock, isEncodingProblem: false, isTruncated: false };
  }

  const dateHeader = findHeader("Date");
  const parsedDate = dateHeader ? Date.parse(dateHeader) : NaN;
  const sentAt = Number.isNaN(parsedDate) ? null : new Date(parsedDate).toISOString();
  const msgIdHeader = findHeader("Message-ID");
  const msgIdClean = msgIdHeader ? msgIdHeader.replace(/^<|>$/g, "") : null;

  return {
    blobId,
    size: rawBuf.length,
    headers,
    messageId: msgIdClean ? [msgIdClean] : null,
    from: parseAddrList(findHeader("From")),
    to: parseAddrList(findHeader("To")),
    cc: parseAddrList(findHeader("Cc")),
    replyTo: parseAddrList(findHeader("Reply-To")),
    subject: findHeader("Subject"),
    sentAt,
    hasAttachment: attachments.some((a) => a.disposition !== "inline"),
    preview: (bodyValues["1"]?.value ?? "").replace(/<[^>]+>/g, " ").trim().slice(0, 256),
    bodyValues,
    textBody,
    htmlBody,
    attachments,
  };
}

function extractSearchTerms(filter: Record<string, unknown> | null | undefined): string[] {
  if (!filter) return [];
  const terms: string[] = [];
  for (const field of ["text", "subject", "body", "from", "to"]) {
    if (typeof filter[field] === "string" && filter[field].trim()) {
      terms.push(
        ...filter[field]
          .trim()
          .split(/\s+/)
          .filter((t) => t.length > 0),
      );
    }
  }
  if (Array.isArray(filter.conditions)) {
    for (const c of filter.conditions) {
      if (c && typeof c === "object") {
        terms.push(...extractSearchTerms(c as Record<string, unknown>));
      }
    }
  }
  return terms;
}

function escapeSnippetHtml(text: string): string {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

function highlightText(text: string | null, terms: string[]): string | null {
  if (!text || terms.length === 0) return null;
  const escapedText = escapeSnippetHtml(text);
  const uniqueEscapedTerms = [...new Set(terms.map((t) => escapeSnippetHtml(t)).filter(Boolean))]
    .sort((a, b) => b.length - a.length)
    .map((t) => t.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
  if (uniqueEscapedTerms.length === 0) return null;

  const regex = new RegExp(`(${uniqueEscapedTerms.join("|")})`, "gi");
  if (!regex.test(escapedText)) return null;
  regex.lastIndex = 0;
  return escapedText.replace(regex, "<mark>$1</mark>");
}

function requiredCapabilityForMethod(methodName: string): string | null {
  const prefix = methodName.split("/")[0];
  switch (prefix) {
    case "PushSubscription":
      return JMAP_CORE_CAPABILITY;
    case "Mailbox":
    case "Thread":
    case "Email":
    case "SearchSnippet":
      return JMAP_MAIL_CAPABILITY;
    case "EmailSubmission":
    case "Identity":
      return JMAP_SUBMISSION_CAPABILITY;
    case "ContactCard":
      return JMAP_CONTACTS_CAPABILITY;
    default:
      return null;
  }
}

export interface JMAPExecutionResult {
  response: JMAPResponse;
  didCommitMutation: boolean;
}

export function executeJMAPRequest(
  store: AccountStore,
  req: JMAPRequest,
): JMAPExecutionResult {
  // Always reconcile fake-clock-driven state transitions before handling RPCs
  store.reconcileTimeDependentState();

  const usingSet = new Set(req.using);
  const createdIds: Record<string, string> = { ...(req.createdIds ?? {}) };
  const methodResponses: Invocation[] = [];
  const changedTypesForSSE = new Set<JMAPDataType>();
  let didCommitMutation = false;

  for (const [methodName, rawArgs, callId] of req.methodCalls) {
    const reqCap = requiredCapabilityForMethod(methodName);
    if (reqCap && !usingSet.has(reqCap)) {
      methodResponses.push([
        "error",
        {
          type: "unknownMethod",
          description: `Method ${methodName} requires capability ${reqCap} in 'using'`,
        },
        callId,
      ]);
      continue;
    }

    const backRefRes = resolveBackReferences(isPlainObject(rawArgs) ? rawArgs : {}, methodResponses);
    if (!backRefRes.ok) {
      methodResponses.push([
        "error",
        { type: "invalidResultReference", description: backRefRes.description },
        callId,
      ]);
      continue;
    }
    const args = backRefRes.resolved;

    // Validate accountId for account-scoped methods (PushSubscription does not require accountId)
    if (!methodName.startsWith("PushSubscription/")) {
      const accountId = args.accountId;
      if (accountId !== store.accountId) {
        methodResponses.push([
          "error",
          {
            type: "accountNotFound",
            description: `Unknown accountId: ${String(accountId)}`,
          },
          callId,
        ]);
        continue;
      }
    }

    try {
      const res = dispatchMethod(
        store,
        methodName,
        args,
        callId,
        createdIds,
        changedTypesForSSE,
      );
      methodResponses.push(...res.invocations);
      if (res.mutated) {
        didCommitMutation = true;
      }
    } catch (err) {
      methodResponses.push([
        "error",
        {
          type: "serverFail",
          description: err instanceof Error ? err.message : String(err),
        },
        callId,
      ]);
    }
  }

  if (changedTypesForSSE.size > 0) {
    store.emitStateChange([...changedTypesForSSE]);
  }

  const response: JMAPResponse = {
    methodResponses,
    sessionState: `s-${store.sessionStateCounter}`,
  };
  if (req.createdIds !== undefined) {
    response.createdIds = createdIds;
  }

  return {
    response,
    didCommitMutation,
  };
}

function validateAndApplyEmailUpdate(
  store: AccountStore,
  email: StoredEmail,
  patch: Record<string, unknown>,
  createdIds: Record<string, string>,
): { ok: true; touchedMailboxes: string[] } | { ok: false; error: SetError } {
  const prevMailboxes = Object.keys(email.mailboxIds);
  const clone: Record<string, unknown> = {
    mailboxIds: { ...email.mailboxIds },
    keywords: { ...email.keywords },
  };
  applyPatchObject(clone, patch, createdIds, new Set(["mailboxIds", "keywords"]));

  if (!isPlainObject(clone.mailboxIds)) {
    return {
      ok: false,
      error: {
        type: "invalidProperties",
        properties: ["mailboxIds"],
        description: "mailboxIds must be an object",
      },
    };
  }

  const validMailboxes: Record<string, boolean> = {};
  for (const [mbId, present] of Object.entries(clone.mailboxIds)) {
    if (!present) continue;
    if (!store.mailboxes.has(mbId)) {
      return {
        ok: false,
        error: {
          type: "invalidProperties",
          properties: ["mailboxIds"],
          description: `Unknown mailboxId: ${mbId}`,
        },
      };
    }
    validMailboxes[mbId] = true;
  }
  const mbCount = Object.keys(validMailboxes).length;
  if (mbCount === 0) {
    return {
      ok: false,
      error: {
        type: "invalidProperties",
        properties: ["mailboxIds"],
        description: "Email must belong to at least one mailbox",
      },
    };
  }
  if (store.config.mailboxMode === "folders" && mbCount > 1) {
    return {
      ok: false,
      error: {
        type: "tooManyMailboxes",
        description: "Folders mode allows at most 1 mailbox per email",
      },
    };
  }

  const nextKeywords: Record<string, boolean> = {};
  if (isPlainObject(clone.keywords)) {
    for (const [k, v] of Object.entries(clone.keywords)) {
      if (v) nextKeywords[k] = true;
    }
  }

  email.mailboxIds = validMailboxes;
  email.keywords = nextKeywords;
  return {
    ok: true,
    touchedMailboxes: [...new Set([...prevMailboxes, ...Object.keys(validMailboxes)])],
  };
}

function wouldCreateMailboxCycle(
  store: AccountStore,
  mailboxId: string,
  candidateParentId: string,
): boolean {
  let cursor: string | null = candidateParentId;
  const visited = new Set<string>();
  while (cursor) {
    if (cursor === mailboxId) return true;
    if (visited.has(cursor)) return true;
    visited.add(cursor);
    cursor = store.mailboxes.get(cursor)?.parentId ?? null;
  }
  return false;
}

function dispatchMethod(
  store: AccountStore,
  methodName: string,
  args: Record<string, unknown>,
  callId: string,
  createdIds: Record<string, string>,
  changedTypes: Set<JMAPDataType>,
): { invocations: Invocation[]; mutated: boolean } {
  const err = (
    type: string,
    description?: string,
  ): { invocations: Invocation[]; mutated: boolean } => ({
    invocations: [["error", description ? { type, description } : { type }, callId]],
    mutated: false,
  });

  const single = (
    invocation: Invocation,
    mutated: boolean,
  ): { invocations: Invocation[]; mutated: boolean } => ({
    invocations: [invocation],
    mutated,
  });

  const checkGetLimit = (ids: unknown): boolean =>
    Array.isArray(ids) && ids.length > store.config.maxObjectsInGet;

  // --- Mailbox ---
  if (methodName === "Mailbox/get") {
    const ids = resolveCreationIdList(args.ids, createdIds);
    if (checkGetLimit(ids)) {
      return err(
        "requestTooLarge",
        `Requested ${ids!.length} objects exceeds maxObjectsInGet (${store.config.maxObjectsInGet})`,
      );
    }
    const properties = Array.isArray(args.properties) ? (args.properties as string[]) : null;
    const list: Record<string, unknown>[] = [];
    const notFound: string[] = [];

    if (ids === null) {
      for (const mb of store.mailboxes.values()) {
        list.push(projectProperties(mb as unknown as Record<string, unknown>, properties));
      }
    } else {
      for (const id of ids) {
        const mb = store.mailboxes.get(id);
        if (mb) {
          list.push(projectProperties(mb as unknown as Record<string, unknown>, properties));
        } else {
          notFound.push(id);
        }
      }
    }
    return single(
      [
        "Mailbox/get",
        {
          accountId: store.accountId,
          state: store.stateToken("Mailbox"),
          list,
          notFound,
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "Mailbox/query") {
    const filter = isPlainObject(args.filter) ? args.filter : null;
    let list = [...store.mailboxes.values()];
    if (filter) {
      if ("parentId" in filter) {
        list = list.filter((m) => m.parentId === filter.parentId);
      }
      if (typeof filter.name === "string") {
        const needle = filter.name.toLowerCase();
        list = list.filter((m) => m.name.toLowerCase().includes(needle));
      }
      if ("role" in filter) {
        list = list.filter((m) => m.role === filter.role);
      }
      if (typeof filter.hasAnyRole === "boolean") {
        list = list.filter((m) => (m.role !== null) === filter.hasAnyRole);
      }
    }
    list.sort((a, b) => a.sortOrder - b.sortOrder || a.name.localeCompare(b.name));
    const position = typeof args.position === "number" ? Math.max(0, args.position) : 0;
    const limit = typeof args.limit === "number" ? Math.max(0, args.limit) : list.length;
    const sliced = list.slice(position, position + limit);

    return single(
      [
        "Mailbox/query",
        {
          accountId: store.accountId,
          queryState: `mq-r${store.resetEpoch}-${store.states.Mailbox}`,
          canCalculateChanges: false,
          position,
          ids: sliced.map((m) => m.id),
          ...(args.calculateTotal ? { total: list.length } : {}),
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "Mailbox/changes") {
    if (typeof args.sinceState !== "string") return err("invalidArguments", "Missing sinceState");
    const res = computeChanges(store, "Mailbox", args.sinceState, args.maxChanges);
    if (!res.ok) return err(res.error.type, res.error.description);
    return single(
      [
        "Mailbox/changes",
        {
          accountId: res.accountId,
          oldState: res.oldState,
          newState: res.newState,
          hasMoreChanges: res.hasMoreChanges,
          created: res.created,
          updated: res.updated,
          destroyed: res.destroyed,
          updatedProperties: null,
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "Mailbox/set") {
    const oldState = store.stateToken("Mailbox");
    if (typeof args.ifInState === "string" && args.ifInState !== oldState) {
      return err("stateMismatch", `Expected state ${oldState}, got ${args.ifInState}`);
    }

    const created: Record<string, Record<string, unknown>> = {};
    const updated: Record<string, Record<string, unknown> | null> = {};
    const destroyed: string[] = [];
    const notCreated: Record<string, SetError> = {};
    const notUpdated: Record<string, SetError> = {};
    const notDestroyed: Record<string, SetError> = {};

    const createMap = isPlainObject(args.create) ? args.create : {};
    for (const [cid, rawSpec] of Object.entries(createMap)) {
      if (!isPlainObject(rawSpec)) {
        notCreated[cid] = { type: "invalidProperties", description: "Create entry must be an object" };
        continue;
      }
      const spec = rawSpec;
      const name = typeof spec.name === "string" ? spec.name.trim() : "";
      if (!name) {
        notCreated[cid] = { type: "invalidProperties", properties: ["name"], description: "Mailbox name required" };
        continue;
      }
      const rawParent = typeof spec.parentId === "string" ? resolveCreationId(spec.parentId, createdIds) : null;
      if (rawParent && !store.mailboxes.has(rawParent)) {
        notCreated[cid] = { type: "invalidProperties", properties: ["parentId"], description: "Parent mailbox not found" };
        continue;
      }
      const id = store.nextId("mb");
      createdIds[cid] = id;
      const mb: Mailbox = {
        id,
        name,
        parentId: rawParent,
        role: typeof spec.role === "string" ? spec.role : null,
        sortOrder: typeof spec.sortOrder === "number" ? spec.sortOrder : 100,
        totalEmails: 0,
        unreadEmails: 0,
        totalThreads: 0,
        unreadThreads: 0,
        myRights: {
          mayReadItems: true,
          mayAddItems: true,
          mayRemoveItems: true,
          maySetSeen: true,
          maySetKeywords: true,
          mayCreateChild: true,
          mayRename: true,
          maySubmit: true,
          mayDelete: true,
        },
        isSubscribed: typeof spec.isSubscribed === "boolean" ? spec.isSubscribed : true,
        color: typeof spec.color === "string" ? spec.color : null,
      };
      store.mailboxes.set(id, mb);
      created[cid] = { id, totalEmails: 0, unreadEmails: 0, totalThreads: 0, unreadThreads: 0 };
    }

    const updateMap = isPlainObject(args.update) ? args.update : {};
    for (const [rawId, rawPatch] of Object.entries(updateMap)) {
      const id = resolveCreationId(rawId, createdIds);
      const mb = store.mailboxes.get(id);
      if (!mb) {
        notUpdated[rawId] = { type: "notFound" };
        continue;
      }
      if (!isPlainObject(rawPatch)) {
        notUpdated[rawId] = { type: "invalidProperties", description: "Update patch must be an object" };
        continue;
      }
      const patch = rawPatch;
      const disallowedProps = Object.keys(patch).filter((k) => !MUTABLE_MAILBOX_PROPERTIES.has(k));
      if (disallowedProps.length > 0) {
        notUpdated[rawId] = {
          type: "invalidProperties",
          properties: disallowedProps,
          description: `Immutable or unknown mailbox properties: ${disallowedProps.join(", ")}`,
        };
        continue;
      }
      if ("parentId" in patch && patch.parentId !== null) {
        if (typeof patch.parentId !== "string") {
          notUpdated[rawId] = { type: "invalidProperties", properties: ["parentId"] };
          continue;
        }
        const resolvedParent = resolveCreationId(patch.parentId, createdIds);
        if (!store.mailboxes.has(resolvedParent) || wouldCreateMailboxCycle(store, id, resolvedParent)) {
          notUpdated[rawId] = {
            type: "invalidProperties",
            properties: ["parentId"],
            description: "Invalid parentId or cycle detected",
          };
          continue;
        }
      }
      applyPatchObject(mb as unknown as Record<string, unknown>, patch, createdIds, new Set());
      updated[rawId] = null;
    }

    const destroyList = Array.isArray(args.destroy) ? (args.destroy as string[]) : [];
    const onDestroyRemoveEmails = Boolean(args.onDestroyRemoveEmails);
    const affectedEmailIds: string[] = [];
    const destroyedEmailIds: string[] = [];
    const updatedThreadIds = new Set<string>();
    const destroyedThreadIds = new Set<string>();

    for (const rawId of destroyList) {
      const id = resolveCreationId(rawId, createdIds);
      const mb = store.mailboxes.get(id);
      if (!mb) {
        notDestroyed[rawId] = { type: "notFound" };
        continue;
      }
      const hasChild = [...store.mailboxes.values()].some((other) => other.parentId === id);
      if (hasChild) {
        notDestroyed[rawId] = {
          type: "mailboxHasChild",
          description: `Mailbox ${id} has child mailboxes`,
        };
        continue;
      }
      const emailsInMailbox = [...store.emails.values()].filter((e) => Boolean(e.mailboxIds[id]));
      if (emailsInMailbox.length > 0 && !onDestroyRemoveEmails) {
        notDestroyed[rawId] = {
          type: "mailboxHasEmail",
          description: `Mailbox ${id} contains ${emailsInMailbox.length} emails`,
        };
        continue;
      }
      if (emailsInMailbox.length > 0 && onDestroyRemoveEmails) {
        for (const em of emailsInMailbox) {
          delete em.mailboxIds[id];
          if (Object.keys(em.mailboxIds).length === 0) {
            const d = store.destroyEmail(em.id);
            if (d) {
              destroyedEmailIds.push(em.id);
              if (d.threadDestroyed) {
                updatedThreadIds.delete(d.threadId);
                destroyedThreadIds.add(d.threadId);
              } else {
                updatedThreadIds.add(d.threadId);
              }
            }
          } else {
            affectedEmailIds.push(em.id);
          }
        }
      }
      store.mailboxes.delete(id);
      destroyed.push(rawId);
    }

    const didChangeMb =
      Object.keys(created).length > 0 ||
      Object.keys(updated).length > 0 ||
      destroyed.length > 0;
    if (didChangeMb) {
      store.recomputeMailboxes();
      store.recordChange("Mailbox", {
        created: Object.values(created).map((c) => String(c.id)),
        updated: Object.keys(updated).map((k) => resolveCreationId(k, createdIds)),
        destroyed: destroyed.map((k) => resolveCreationId(k, createdIds)),
      });
      changedTypes.add("Mailbox");
    }
    if (affectedEmailIds.length > 0 || destroyedEmailIds.length > 0) {
      store.recordChange("Email", {
        updated: affectedEmailIds,
        destroyed: destroyedEmailIds,
      });
      changedTypes.add("Email");
    }
    if (updatedThreadIds.size > 0 || destroyedThreadIds.size > 0) {
      store.recordChange("Thread", {
        updated: [...updatedThreadIds],
        destroyed: [...destroyedThreadIds],
      });
      changedTypes.add("Thread");
    }

    return single(
      [
        "Mailbox/set",
        {
          accountId: store.accountId,
          oldState,
          newState: store.stateToken("Mailbox"),
          created: Object.keys(created).length > 0 ? created : null,
          updated: Object.keys(updated).length > 0 ? updated : null,
          destroyed: destroyed.length > 0 ? destroyed : null,
          notCreated: Object.keys(notCreated).length > 0 ? notCreated : null,
          notUpdated: Object.keys(notUpdated).length > 0 ? notUpdated : null,
          notDestroyed: Object.keys(notDestroyed).length > 0 ? notDestroyed : null,
        },
        callId,
      ],
      didChangeMb,
    );
  }

  // --- Thread ---
  if (methodName === "Thread/get") {
    const ids = resolveCreationIdList(args.ids, createdIds);
    if (checkGetLimit(ids)) {
      return err(
        "requestTooLarge",
        `Requested ${ids!.length} objects exceeds maxObjectsInGet (${store.config.maxObjectsInGet})`,
      );
    }
    const list: Array<{ id: string; emailIds: string[] }> = [];
    const notFound: string[] = [];
    if (ids === null) {
      for (const th of store.threads.values()) {
        list.push({ id: th.id, emailIds: [...th.emailIds] });
      }
    } else {
      for (const id of ids) {
        const th = store.threads.get(id);
        if (th) {
          list.push({ id: th.id, emailIds: [...th.emailIds] });
        } else {
          notFound.push(id);
        }
      }
    }
    return single(
      [
        "Thread/get",
        {
          accountId: store.accountId,
          state: store.stateToken("Thread"),
          list,
          notFound,
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "Thread/changes") {
    if (typeof args.sinceState !== "string") return err("invalidArguments", "Missing sinceState");
    const res = computeChanges(store, "Thread", args.sinceState, args.maxChanges);
    if (!res.ok) return err(res.error.type, res.error.description);
    return single(
      [
        "Thread/changes",
        {
          accountId: res.accountId,
          oldState: res.oldState,
          newState: res.newState,
          hasMoreChanges: res.hasMoreChanges,
          created: res.created,
          updated: res.updated,
          destroyed: res.destroyed,
        },
        callId,
      ],
      false,
    );
  }

  // --- Email ---
  if (methodName === "Email/query") {
    const filter = isPlainObject(args.filter) ? args.filter : null;
    const sort = Array.isArray(args.sort)
      ? (args.sort as Array<{ property: string; isAscending?: boolean }>)
      : null;
    const collapseThreads = Boolean(args.collapseThreads);

    const allIds = queryEmailsOrdered(store, filter, sort, collapseThreads);
    const filterKey = JSON.stringify({ filter, sort, collapseThreads });
    const queryState = `eq-r${store.resetEpoch}-e${store.states.Email}-m${store.states.Mailbox}`;
    storeQuerySnapshot(store, `${queryState}|${filterKey}`, {
      filterKey,
      ids: allIds,
    });

    let startIndex = typeof args.position === "number" ? args.position : 0;
    if (startIndex < 0) {
      startIndex = Math.max(0, allIds.length + startIndex);
    }
    if (typeof args.anchor === "string") {
      const anchorIdx = allIds.indexOf(args.anchor);
      if (anchorIdx === -1) {
        return err("anchorNotFound", `Anchor ${args.anchor} not found`);
      }
      const anchorOffset = typeof args.anchorOffset === "number" ? args.anchorOffset : 0;
      startIndex = Math.max(0, anchorIdx + anchorOffset);
    }

    const limit = typeof args.limit === "number" ? Math.max(0, args.limit) : allIds.length;
    const pageIds = allIds.slice(startIndex, startIndex + limit);

    return single(
      [
        "Email/query",
        {
          accountId: store.accountId,
          queryState,
          canCalculateChanges: true,
          position: startIndex,
          ids: pageIds,
          ...(args.calculateTotal ? { total: allIds.length } : {}),
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "Email/queryChanges") {
    if (typeof args.sinceQueryState !== "string") {
      return err("invalidArguments", "Missing sinceQueryState");
    }
    if (store.config.cannotCalculateChangesTypes.includes("EmailQuery")) {
      return err("cannotCalculateChanges", "Injected cannotCalculateChanges for Email/queryChanges");
    }
    const filter = isPlainObject(args.filter) ? args.filter : null;
    const sort = Array.isArray(args.sort)
      ? (args.sort as Array<{ property: string; isAscending?: boolean }>)
      : null;
    const collapseThreads = Boolean(args.collapseThreads);
    const filterKey = JSON.stringify({ filter, sort, collapseThreads });

    const snapshots = getAccountSnapshots(store);
    const prev = snapshots.get(`${args.sinceQueryState}|${filterKey}`);
    if (!prev) {
      return err("cannotCalculateChanges", `Unknown sinceQueryState: ${args.sinceQueryState}`);
    }

    const newIds = queryEmailsOrdered(store, filter, sort, collapseThreads);
    const newQueryState = `eq-r${store.resetEpoch}-e${store.states.Email}-m${store.states.Mailbox}`;
    storeQuerySnapshot(store, `${newQueryState}|${filterKey}`, { filterKey, ids: newIds });

    const newSet = new Set(newIds);
    const oldSet = new Set(prev.ids);
    const removed = prev.ids.filter((id) => !newSet.has(id));
    const added: Array<{ id: string; index: number }> = [];
    newIds.forEach((id, index) => {
      if (!oldSet.has(id)) {
        added.push({ id, index });
      }
    });

    // Also include repositioned items cleanly (remove + re-add)
    const remainingOldOrder = prev.ids.filter((id) => newSet.has(id));
    const remainingNewOrder = newIds.filter((id) => oldSet.has(id));
    for (let i = 0; i < remainingNewOrder.length; i++) {
      if (remainingOldOrder[i] !== remainingNewOrder[i]) {
        const id = remainingNewOrder[i];
        if (!removed.includes(id)) removed.push(id);
        const targetIdx = newIds.indexOf(id);
        if (!added.some((a) => a.id === id)) {
          added.push({ id, index: targetIdx });
        }
      }
    }
    added.sort((a, b) => a.index - b.index);

    return single(
      [
        "Email/queryChanges",
        {
          accountId: store.accountId,
          oldQueryState: args.sinceQueryState,
          newQueryState,
          removed,
          added,
          ...(args.calculateTotal ? { total: newIds.length } : {}),
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "Email/get") {
    const ids = resolveCreationIdList(args.ids, createdIds);
    if (checkGetLimit(ids)) {
      return err(
        "requestTooLarge",
        `Requested ${ids!.length} objects exceeds maxObjectsInGet (${store.config.maxObjectsInGet})`,
      );
    }
    const list: Record<string, unknown>[] = [];
    const notFound: string[] = [];

    if (ids === null) {
      for (const em of store.emails.values()) {
        list.push(formatEmailForGet(em, args));
      }
    } else {
      for (const id of ids) {
        const em = store.emails.get(id);
        if (em) {
          list.push(formatEmailForGet(em, args));
        } else {
          notFound.push(id);
        }
      }
    }

    return single(
      [
        "Email/get",
        {
          accountId: store.accountId,
          state: store.stateToken("Email"),
          list,
          notFound,
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "Email/changes") {
    if (typeof args.sinceState !== "string") return err("invalidArguments", "Missing sinceState");
    const res = computeChanges(store, "Email", args.sinceState, args.maxChanges);
    if (!res.ok) return err(res.error.type, res.error.description);
    return single(
      [
        "Email/changes",
        {
          accountId: res.accountId,
          oldState: res.oldState,
          newState: res.newState,
          hasMoreChanges: res.hasMoreChanges,
          created: res.created,
          updated: res.updated,
          destroyed: res.destroyed,
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "Email/set") {
    const oldState = store.stateToken("Email");
    if (typeof args.ifInState === "string" && args.ifInState !== oldState) {
      return err("stateMismatch", `Expected state ${oldState}, got ${args.ifInState}`);
    }

    const created: Record<string, Record<string, unknown>> = {};
    const updated: Record<string, Record<string, unknown> | null> = {};
    const destroyed: string[] = [];
    const notCreated: Record<string, SetError> = {};
    const notUpdated: Record<string, SetError> = {};
    const notDestroyed: Record<string, SetError> = {};

    const createdThreadIds: string[] = [];
    const updatedThreadIds = new Set<string>();
    const destroyedThreadIds = new Set<string>();
    const touchedMailboxes = new Set<string>();

    const createMap = isPlainObject(args.create) ? args.create : {};
    for (const [cid, rawSpec] of Object.entries(createMap)) {
      if (!isPlainObject(rawSpec)) {
        notCreated[cid] = { type: "invalidProperties", description: "Create entry must be an object" };
        continue;
      }
      const spec = rawSpec;
      const rawMailboxIds = spec.mailboxIds;
      if (!isPlainObject(rawMailboxIds) || Object.keys(rawMailboxIds).length === 0) {
        notCreated[cid] = {
          type: "invalidProperties",
          properties: ["mailboxIds"],
          description: "Email must belong to at least one mailbox",
        };
        continue;
      }

      const resolvedMailboxIds: Record<string, boolean> = {};
      let badMailbox = false;
      for (const [mbKey, val] of Object.entries(rawMailboxIds)) {
        if (!val) continue;
        const mbId = resolveCreationId(mbKey, createdIds);
        if (!store.mailboxes.has(mbId)) {
          badMailbox = true;
          break;
        }
        resolvedMailboxIds[mbId] = true;
      }
      const mbCount = Object.keys(resolvedMailboxIds).length;
      if (badMailbox || mbCount === 0) {
        notCreated[cid] = {
          type: "invalidProperties",
          properties: ["mailboxIds"],
          description: "Invalid mailboxId",
        };
        continue;
      }
      if (store.config.mailboxMode === "folders" && mbCount > 1) {
        notCreated[cid] = {
          type: "tooManyMailboxes",
          description: "Folders mode allows at most 1 mailbox per email",
        };
        continue;
      }
      for (const mbId of Object.keys(resolvedMailboxIds)) touchedMailboxes.add(mbId);

      const emailId = store.nextId("em");
      createdIds[cid] = emailId;

      // Resolve threadId via inReplyTo/references if matching an existing email
      const inReplyTo = Array.isArray(spec.inReplyTo) ? (spec.inReplyTo as string[]) : undefined;
      const references = Array.isArray(spec.references) ? (spec.references as string[]) : undefined;
      let threadId: string | null = null;
      const replyTargets = [...(inReplyTo ?? []), ...(references ?? [])];
      if (replyTargets.length > 0) {
        for (const existing of store.emails.values()) {
          if (existing.messageId?.some((mid) => replyTargets.includes(mid))) {
            threadId = existing.threadId;
            break;
          }
        }
      }
      const isNewThread = !threadId;
      if (!threadId) {
        threadId = store.nextId("th");
      }

      // Extract text & html bodies from bodyValues/textBody/htmlBody
      const bvMap = isPlainObject(spec.bodyValues)
        ? (spec.bodyValues as Record<string, { value?: string }>)
        : {};
      let textBodyStr: string | undefined;
      let htmlBodyStr: string | undefined;

      const textParts = Array.isArray(spec.textBody)
        ? (spec.textBody as Array<{ partId?: string }>)
        : [];
      const htmlParts = Array.isArray(spec.htmlBody)
        ? (spec.htmlBody as Array<{ partId?: string }>)
        : [];

      if (textParts.length > 0 && textParts[0].partId && bvMap[textParts[0].partId]) {
        textBodyStr = String(bvMap[textParts[0].partId].value ?? "");
      }
      if (htmlParts.length > 0 && htmlParts[0].partId && bvMap[htmlParts[0].partId]) {
        htmlBodyStr = String(bvMap[htmlParts[0].partId].value ?? "");
      }
      if (textBodyStr === undefined && htmlBodyStr === undefined) {
        const firstVal = Object.values(bvMap)[0]?.value;
        textBodyStr = typeof firstVal === "string" ? firstVal : "";
      }

      const rawAttachments = Array.isArray(spec.attachments)
        ? (spec.attachments as Array<{ blobId?: string; name?: string; type?: string; disposition?: string; cid?: string }>)
        : [];

      // Validate referenced attachment blobs exist
      const missingBlobs = rawAttachments
        .map((att) => att.blobId)
        .filter((blobId): blobId is string => !!blobId && !store.blobs.has(blobId));
      if (missingBlobs.length > 0) {
        notCreated[cid] = {
          type: "blobNotFound",
          description: "Attachment blobId not found",
          notFound: missingBlobs,
        };
        delete createdIds[cid];
        continue;
      }

      const msgIdHeader =
        Array.isArray(spec.messageId) && typeof spec.messageId[0] === "string"
          ? spec.messageId[0]
          : `${emailId}@fastermail.test`;

      const emailSpec: EmailSeedSpec = {
        id: emailId,
        threadId,
        mailboxIds: resolvedMailboxIds,
        keywords: isPlainObject(spec.keywords) ? (spec.keywords as Record<string, boolean>) : {},
        receivedAt: typeof spec.receivedAt === "string" ? spec.receivedAt : store.nowIso(),
        sentAt: typeof spec.sentAt === "string" ? spec.sentAt : store.nowIso(),
        messageId: msgIdHeader,
        inReplyTo,
        references,
        from: Array.isArray(spec.from) ? (spec.from as EmailAddress[]) : [{ name: "David Sansome", email: "david@fastermail.test" }],
        to: Array.isArray(spec.to) ? (spec.to as EmailAddress[]) : [],
        cc: Array.isArray(spec.cc) ? (spec.cc as EmailAddress[]) : undefined,
        replyTo: Array.isArray(spec.replyTo) ? (spec.replyTo as EmailAddress[]) : undefined,
        subject: typeof spec.subject === "string" ? spec.subject : "",
        textBody: textBodyStr,
        htmlBody: htmlBodyStr,
      };

      const stored = createStoredEmailFromSpec(store.accountId, emailSpec, store.blobs);
      if (Array.isArray(spec.bcc)) {
        stored.bcc = spec.bcc as EmailAddress[];
      }

      // Attach uploaded blobs directly
      let nextPartNum = Object.keys(stored.bodyValues).length + 1;
      for (const att of rawAttachments) {
        if (!att.blobId) continue;
        const blob = store.blobs.get(att.blobId)!;
        const part: EmailBodyPart = {
          partId: String(nextPartNum++),
          blobId: blob.blobId,
          size: blob.data.length,
          headers: [],
          name: att.name ?? blob.name,
          type: att.type ?? blob.type,
          charset: null,
          disposition: att.disposition ?? "attachment",
          cid: att.cid ?? null,
          language: null,
          location: null,
        };
        stored.attachments.push(part);
        if (part.disposition !== "inline") {
          stored.hasAttachment = true;
        }
      }

      store.emails.set(emailId, stored);

      if (isNewThread) {
        store.threads.set(threadId, { id: threadId, emailIds: [emailId] });
        createdThreadIds.push(threadId);
      } else {
        const th = store.threads.get(threadId)!;
        th.emailIds.push(emailId);
        updatedThreadIds.add(threadId);
      }

      created[cid] = {
        id: emailId,
        blobId: stored.blobId,
        threadId: stored.threadId,
        size: stored.size,
      };
    }

    const updateMap = isPlainObject(args.update) ? args.update : {};
    for (const [rawId, rawPatch] of Object.entries(updateMap)) {
      const id = resolveCreationId(rawId, createdIds);
      const email = store.emails.get(id);
      if (!email) {
        notUpdated[rawId] = { type: "notFound" };
        continue;
      }
      if (!isPlainObject(rawPatch)) {
        notUpdated[rawId] = { type: "invalidProperties", description: "Update patch must be an object" };
        continue;
      }
      const res = validateAndApplyEmailUpdate(store, email, rawPatch, createdIds);
      if (!res.ok) {
        notUpdated[rawId] = res.error;
        continue;
      }
      for (const mbId of res.touchedMailboxes) touchedMailboxes.add(mbId);
      updated[rawId] = null;
    }

    const destroyList = Array.isArray(args.destroy) ? (args.destroy as string[]) : [];
    for (const rawId of destroyList) {
      const id = resolveCreationId(rawId, createdIds);
      const d = store.destroyEmail(id);
      if (!d) {
        notDestroyed[rawId] = { type: "notFound" };
        continue;
      }
      for (const mbId of d.mailboxIds) touchedMailboxes.add(mbId);
      if (d.threadDestroyed) {
        updatedThreadIds.delete(d.threadId);
        destroyedThreadIds.add(d.threadId);
      } else {
        updatedThreadIds.add(d.threadId);
      }
      destroyed.push(rawId);
    }

    const didChangeEmail =
      Object.keys(created).length > 0 ||
      Object.keys(updated).length > 0 ||
      destroyed.length > 0;

    if (didChangeEmail) {
      store.recomputeMailboxes();
      store.recordChange("Email", {
        created: Object.values(created).map((c) => String(c.id)),
        updated: Object.keys(updated).map((k) => resolveCreationId(k, createdIds)),
        destroyed: destroyed.map((k) => resolveCreationId(k, createdIds)),
      });
      changedTypes.add("Email");

      if (
        createdThreadIds.length > 0 ||
        updatedThreadIds.size > 0 ||
        destroyedThreadIds.size > 0
      ) {
        store.recordChange("Thread", {
          created: createdThreadIds,
          updated: [...updatedThreadIds],
          destroyed: [...destroyedThreadIds],
        });
        changedTypes.add("Thread");
      }

      if (touchedMailboxes.size > 0) {
        store.recordChange("Mailbox", { updated: [...touchedMailboxes] });
        changedTypes.add("Mailbox");
      }
    }

    return single(
      [
        "Email/set",
        {
          accountId: store.accountId,
          oldState,
          newState: store.stateToken("Email"),
          created: Object.keys(created).length > 0 ? created : null,
          updated: Object.keys(updated).length > 0 ? updated : null,
          destroyed: destroyed.length > 0 ? destroyed : null,
          notCreated: Object.keys(notCreated).length > 0 ? notCreated : null,
          notUpdated: Object.keys(notUpdated).length > 0 ? notUpdated : null,
          notDestroyed: Object.keys(notDestroyed).length > 0 ? notDestroyed : null,
        },
        callId,
      ],
      didChangeEmail,
    );
  }

  if (methodName === "Email/parse") {
    const blobIds = Array.isArray(args.blobIds) ? (args.blobIds as string[]) : [];
    const parsed: Record<string, Record<string, unknown>> = {};
    const notParsable: string[] = [];
    const notFound: string[] = [];

    for (const blobId of blobIds) {
      const blob = store.blobs.get(blobId);
      if (!blob) {
        notFound.push(blobId);
        continue;
      }
      try {
        parsed[blobId] = parseRawRfc5322Blob(blob.data, blobId);
      } catch {
        notParsable.push(blobId);
      }
    }

    return single(
      [
        "Email/parse",
        {
          accountId: store.accountId,
          parsed,
          notParsable,
          notFound,
        },
        callId,
      ],
      false,
    );
  }

  // --- EmailSubmission ---
  if (methodName === "EmailSubmission/query") {
    const filter = isPlainObject(args.filter) ? args.filter : null;
    let list = [...store.submissions.values()];
    if (filter) {
      if (Array.isArray(filter.identityIds)) {
        const set = new Set(filter.identityIds as string[]);
        list = list.filter((s) => set.has(s.identityId));
      }
      if (Array.isArray(filter.emailIds)) {
        const set = new Set(filter.emailIds as string[]);
        list = list.filter((s) => set.has(s.emailId));
      }
      if (Array.isArray(filter.threadIds)) {
        const set = new Set(filter.threadIds as string[]);
        list = list.filter((s) => set.has(s.threadId));
      }
      if (typeof filter.undoStatus === "string") {
        list = list.filter((s) => s.undoStatus === filter.undoStatus);
      }
      if (typeof filter.before === "string") {
        list = list.filter((s) => Date.parse(s.sendAt) < Date.parse(filter.before as string));
      }
      if (typeof filter.after === "string") {
        list = list.filter((s) => Date.parse(s.sendAt) >= Date.parse(filter.after as string));
      }
    }
    list.sort((a, b) => Date.parse(b.sendAt) - Date.parse(a.sendAt));
    const position = typeof args.position === "number" ? Math.max(0, args.position) : 0;
    const limit = typeof args.limit === "number" ? Math.max(0, args.limit) : list.length;
    const sliced = list.slice(position, position + limit);

    return single(
      [
        "EmailSubmission/query",
        {
          accountId: store.accountId,
          queryState: `esq-r${store.resetEpoch}-${store.states.EmailSubmission}`,
          canCalculateChanges: false,
          position,
          ids: sliced.map((s) => s.id),
          ...(args.calculateTotal ? { total: list.length } : {}),
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "EmailSubmission/get") {
    const ids = resolveCreationIdList(args.ids, createdIds);
    if (checkGetLimit(ids)) {
      return err(
        "requestTooLarge",
        `Requested ${ids!.length} objects exceeds maxObjectsInGet (${store.config.maxObjectsInGet})`,
      );
    }
    const properties = Array.isArray(args.properties) ? (args.properties as string[]) : null;
    const list: Record<string, unknown>[] = [];
    const notFound: string[] = [];

    if (ids === null) {
      for (const sub of store.submissions.values()) {
        list.push(projectProperties(sub as unknown as Record<string, unknown>, properties));
      }
    } else {
      for (const id of ids) {
        const sub = store.submissions.get(id);
        if (sub) {
          list.push(projectProperties(sub as unknown as Record<string, unknown>, properties));
        } else {
          notFound.push(id);
        }
      }
    }
    return single(
      [
        "EmailSubmission/get",
        {
          accountId: store.accountId,
          state: store.stateToken("EmailSubmission"),
          list,
          notFound,
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "EmailSubmission/changes") {
    if (typeof args.sinceState !== "string") return err("invalidArguments", "Missing sinceState");
    const res = computeChanges(store, "EmailSubmission", args.sinceState, args.maxChanges);
    if (!res.ok) return err(res.error.type, res.error.description);
    return single(
      [
        "EmailSubmission/changes",
        {
          accountId: res.accountId,
          oldState: res.oldState,
          newState: res.newState,
          hasMoreChanges: res.hasMoreChanges,
          created: res.created,
          updated: res.updated,
          destroyed: res.destroyed,
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "EmailSubmission/set") {
    const oldState = store.stateToken("EmailSubmission");
    if (typeof args.ifInState === "string" && args.ifInState !== oldState) {
      return err("stateMismatch", `Expected state ${oldState}, got ${args.ifInState}`);
    }

    const oldEmailState = store.stateToken("Email");
    const created: Record<string, Record<string, unknown>> = {};
    const updated: Record<string, Record<string, unknown> | null> = {};
    const destroyed: string[] = [];
    const notCreated: Record<string, SetError> = {};
    const notUpdated: Record<string, SetError> = {};
    const notDestroyed: Record<string, SetError> = {};

    const onSuccessUpdateEmail = isPlainObject(args.onSuccessUpdateEmail)
      ? (args.onSuccessUpdateEmail as Record<string, Record<string, unknown>>)
      : null;
    const onSuccessDestroyEmail = Array.isArray(args.onSuccessDestroyEmail)
      ? (args.onSuccessDestroyEmail as string[])
      : null;

    const implicitEmailUpdated: Record<string, null> = {};
    const implicitEmailNotUpdated: Record<string, SetError> = {};
    const implicitEmailDestroyed: string[] = [];
    const implicitEmailNotDestroyed: Record<string, SetError> = {};
    const updatedThreadIds = new Set<string>();
    const destroyedThreadIds = new Set<string>();
    const touchedMailboxes = new Set<string>();
    let triggeredImplicitEmailSet = false;

    const applyEmailSideEffects = (keysToCheck: string[], emailId: string): void => {
      if (onSuccessUpdateEmail) {
        let matchedPatch: Record<string, unknown> | undefined;
        for (const k of keysToCheck) {
          if (k in onSuccessUpdateEmail) {
            matchedPatch = onSuccessUpdateEmail[k];
            break;
          }
        }
        if (matchedPatch !== undefined) {
          triggeredImplicitEmailSet = true;
          const targetEmail = store.emails.get(emailId);
          if (!targetEmail) {
            implicitEmailNotUpdated[emailId] = { type: "notFound" };
          } else if (!isPlainObject(matchedPatch)) {
            implicitEmailNotUpdated[emailId] = {
              type: "invalidProperties",
              description: "onSuccessUpdateEmail patch must be an object",
            };
          } else {
            const res = validateAndApplyEmailUpdate(store, targetEmail, matchedPatch, createdIds);
            if (!res.ok) {
              implicitEmailNotUpdated[emailId] = res.error;
            } else {
              for (const mbId of res.touchedMailboxes) touchedMailboxes.add(mbId);
              implicitEmailUpdated[emailId] = null;
            }
          }
        }
      }

      if (onSuccessDestroyEmail && keysToCheck.some((k) => onSuccessDestroyEmail.includes(k))) {
        triggeredImplicitEmailSet = true;
        const d = store.destroyEmail(emailId);
        if (!d) {
          implicitEmailNotDestroyed[emailId] = { type: "notFound" };
        } else {
          for (const mbId of d.mailboxIds) touchedMailboxes.add(mbId);
          if (d.threadDestroyed) {
            updatedThreadIds.delete(d.threadId);
            destroyedThreadIds.add(d.threadId);
          } else {
            updatedThreadIds.add(d.threadId);
          }
          implicitEmailDestroyed.push(emailId);
        }
      }
    };

    const createMap = isPlainObject(args.create) ? args.create : {};
    for (const [cid, rawSpec] of Object.entries(createMap)) {
      if (!isPlainObject(rawSpec)) {
        notCreated[cid] = { type: "invalidProperties", description: "Create entry must be an object" };
        continue;
      }
      const spec = rawSpec;
      const identityId = typeof spec.identityId === "string" ? spec.identityId : "";
      const identity = store.identities.get(identityId);
      if (!identity) {
        notCreated[cid] = {
          type: "invalidProperties",
          properties: ["identityId"],
          description: `Identity ${identityId} not found`,
        };
        continue;
      }

      const rawEmailId = typeof spec.emailId === "string" ? spec.emailId : "";
      const emailId = resolveCreationId(rawEmailId, createdIds);
      const email = store.emails.get(emailId);
      if (!email) {
        notCreated[cid] = {
          type: "invalidProperties",
          properties: ["emailId"],
          description: `Email ${rawEmailId} not found`,
        };
        continue;
      }

      // Check From header against Identity
      const headerFrom = email.from?.[0]?.email;
      if (headerFrom && !identityMatchesAddress(identity.email, headerFrom)) {
        notCreated[cid] = {
          type: "forbiddenFrom",
          description: `From address ${headerFrom} is not permitted for identity ${identity.email}`,
        };
        continue;
      }

      let finalEnvelope: Envelope;
      if ("envelope" in spec && spec.envelope !== null && spec.envelope !== undefined) {
        // STRICT RFC 8621 Envelope validation: explicit envelope MUST have mailFrom AND non-empty rcptTo!
        if (!isPlainObject(spec.envelope)) {
          notCreated[cid] = {
            type: "invalidProperties",
            properties: ["envelope"],
            description: "envelope must be an object",
          };
          continue;
        }
        const rawEnv = spec.envelope;
        const rawMailFrom = rawEnv.mailFrom;
        const rawRcptTo = rawEnv.rcptTo;

        if (
          !isPlainObject(rawMailFrom) ||
          typeof rawMailFrom.email !== "string" ||
          rawMailFrom.email.trim().length === 0
        ) {
          notCreated[cid] = {
            type: "invalidProperties",
            properties: ["envelope"],
            description: "Explicit envelope must include a non-empty mailFrom.email",
          };
          continue;
        }

        if (!Array.isArray(rawRcptTo) || rawRcptTo.length === 0) {
          notCreated[cid] = {
            type: "invalidProperties",
            properties: ["envelope"],
            description: "Explicit envelope must include a non-empty rcptTo array",
          };
          continue;
        }

        const parsedRcptTo: Envelope["rcptTo"] = [];
        let badRcpt = false;
        for (const r of rawRcptTo) {
          if (
            !isPlainObject(r) ||
            typeof r.email !== "string" ||
            r.email.trim().length === 0
          ) {
            badRcpt = true;
            break;
          }
          parsedRcptTo.push({
            email: r.email.trim(),
            parameters: isPlainObject(r.parameters)
              ? (r.parameters as Record<string, string | null>)
              : null,
          });
        }
        if (badRcpt) {
          notCreated[cid] = {
            type: "invalidProperties",
            properties: ["envelope"],
            description: "Every envelope.rcptTo entry must have a non-empty email",
          };
          continue;
        }

        if (!identityMatchesAddress(identity.email, rawMailFrom.email)) {
          notCreated[cid] = {
            type: "forbiddenFrom",
            description: `Envelope mailFrom ${rawMailFrom.email} is not permitted for identity ${identity.email}`,
          };
          continue;
        }

        finalEnvelope = {
          mailFrom: {
            email: rawMailFrom.email.trim(),
            parameters: isPlainObject(rawMailFrom.parameters)
              ? (rawMailFrom.parameters as Record<string, string | null>)
              : null,
          },
          rcptTo: parsedRcptTo,
        };
      } else {
        // Derive envelope from Email headers (deduplicated case-insensitively)
        const mailFromAddr =
          email.from?.[0]?.email ??
          (identity.email.startsWith("*@")
            ? `david${identity.email.slice(1)}`
            : identity.email);
        const seenRcpt = new Set<string>();
        const allRcpts: Envelope["rcptTo"] = [];
        for (const addr of [...(email.to ?? []), ...(email.cc ?? []), ...(email.bcc ?? [])]) {
          const lower = addr.email.trim().toLowerCase();
          if (!lower || seenRcpt.has(lower)) continue;
          seenRcpt.add(lower);
          allRcpts.push({ email: addr.email.trim(), parameters: null });
        }
        if (allRcpts.length === 0) {
          notCreated[cid] = {
            type: "noRecipients",
            description: "Email has no To/Cc/Bcc recipients and no explicit envelope",
          };
          continue;
        }
        finalEnvelope = {
          mailFrom: { email: mailFromAddr, parameters: null },
          rcptTo: allRcpts,
        };
      }

      // Check FUTURERELEASE HOLDFOR / HOLDUNTIL parameters
      let sendAtMs = store.nowMs;
      let undoStatus: "pending" | "final" = "final";
      const params = finalEnvelope.mailFrom.parameters;
      if (params) {
        const normalizedParams = new Map<string, string | null>();
        for (const [k, v] of Object.entries(params)) {
          normalizedParams.set(k.toUpperCase(), v === null ? null : String(v));
        }

        const holdForRaw = normalizedParams.get("HOLDFOR");
        const holdUntilRaw = normalizedParams.get("HOLDUNTIL");
        if (holdForRaw !== undefined && holdUntilRaw !== undefined) {
          notCreated[cid] = {
            type: "invalidProperties",
            properties: ["envelope"],
            description: "Cannot specify both HOLDFOR and HOLDUNTIL",
          };
          continue;
        }

        if (holdForRaw !== undefined) {
          if (holdForRaw === null || !/^\d{1,9}$/.test(holdForRaw)) {
            notCreated[cid] = {
              type: "invalidProperties",
              properties: ["envelope"],
              description: "HOLDFOR must be an integer number of seconds",
            };
            continue;
          }
          const secs = Number(holdForRaw);
          if (secs > store.config.maxDelayedSend) {
            notCreated[cid] = {
              type: "invalidProperties",
              properties: ["envelope"],
              description: `HOLDFOR must be between 0 and ${store.config.maxDelayedSend} seconds`,
            };
            continue;
          }
          sendAtMs = store.nowMs + secs * 1000;
          undoStatus = secs === 0 ? "final" : "pending";
        } else if (holdUntilRaw !== undefined) {
          const targetMs = holdUntilRaw ? Date.parse(holdUntilRaw) : NaN;
          if (
            Number.isNaN(targetMs) ||
            targetMs <= store.nowMs ||
            targetMs - store.nowMs > store.config.maxDelayedSend * 1000
          ) {
            notCreated[cid] = {
              type: "invalidProperties",
              properties: ["envelope"],
              description: `HOLDUNTIL must be a valid future timestamp within ${store.config.maxDelayedSend} seconds`,
            };
            continue;
          }
          sendAtMs = targetMs;
          undoStatus = "pending";
        }
      }

      const subId = store.nextId("sub");
      createdIds[cid] = subId;

      const deliveryStatus: EmailSubmission["deliveryStatus"] =
        undoStatus === "final"
          ? Object.fromEntries(
              finalEnvelope.rcptTo.map((r) => [
                r.email,
                {
                  smtpReply: "250 2.0.0 Ok: delivered by fake-jmap",
                  delivered: "yes" as const,
                  displayed: "unknown" as const,
                },
              ]),
            )
          : null;

      const submission: EmailSubmission = {
        id: subId,
        identityId,
        emailId,
        threadId: email.threadId,
        envelope: finalEnvelope,
        sendAt: new Date(sendAtMs).toISOString(),
        undoStatus,
        deliveryStatus,
        dsnBlobIds: [],
        mdnBlobIds: [],
      };
      store.submissions.set(subId, submission);
      created[cid] = {
        id: subId,
        threadId: submission.threadId,
        sendAt: submission.sendAt,
        undoStatus: submission.undoStatus,
      };

      applyEmailSideEffects([`#${cid}`, subId], emailId);
    }

    const updateMap = isPlainObject(args.update) ? args.update : {};
    for (const [rawId, rawPatch] of Object.entries(updateMap)) {
      const id = resolveCreationId(rawId, createdIds);
      const sub = store.submissions.get(id);
      if (!sub) {
        notUpdated[rawId] = { type: "notFound" };
        continue;
      }
      if (!isPlainObject(rawPatch)) {
        notUpdated[rawId] = { type: "invalidProperties", description: "Update patch must be an object" };
        continue;
      }

      if (rawPatch.undoStatus === "canceled") {
        if (sub.undoStatus !== "pending" || Date.parse(sub.sendAt) <= store.nowMs) {
          notUpdated[rawId] = {
            type: "cannotUnsend",
            description: "Submission can no longer be canceled because hold period expired or message is final",
          };
          continue;
        }
        sub.undoStatus = "canceled";
        updated[rawId] = null;
        applyEmailSideEffects([rawId, id], sub.emailId);
      } else {
        notUpdated[rawId] = {
          type: "invalidProperties",
          properties: Object.keys(rawPatch),
          description: "Only undoStatus: 'canceled' is supported on EmailSubmission/set update",
        };
      }
    }

    const destroyList = Array.isArray(args.destroy) ? (args.destroy as string[]) : [];
    for (const rawId of destroyList) {
      const id = resolveCreationId(rawId, createdIds);
      const existingSub = store.submissions.get(id);
      if (!existingSub) {
        notDestroyed[rawId] = { type: "notFound" };
        continue;
      }
      store.submissions.delete(id);
      destroyed.push(rawId);
      applyEmailSideEffects([rawId, id], existingSub.emailId);
    }

    const didChangeSub =
      Object.keys(created).length > 0 ||
      Object.keys(updated).length > 0 ||
      destroyed.length > 0;
    if (didChangeSub) {
      store.recordChange("EmailSubmission", {
        created: Object.values(created).map((c) => String(c.id)),
        updated: Object.keys(updated).map((k) => resolveCreationId(k, createdIds)),
        destroyed: destroyed.map((k) => resolveCreationId(k, createdIds)),
      });
      changedTypes.add("EmailSubmission");
    }

    const emailUpdatedIds = Object.keys(implicitEmailUpdated);
    const didChangeEmail = emailUpdatedIds.length > 0 || implicitEmailDestroyed.length > 0;
    if (didChangeEmail) {
      store.recomputeMailboxes();
      store.recordChange("Email", {
        updated: emailUpdatedIds,
        destroyed: implicitEmailDestroyed,
      });
      changedTypes.add("Email");
      if (updatedThreadIds.size > 0 || destroyedThreadIds.size > 0) {
        store.recordChange("Thread", {
          updated: [...updatedThreadIds],
          destroyed: [...destroyedThreadIds],
        });
        changedTypes.add("Thread");
      }
      if (touchedMailboxes.size > 0) {
        store.recordChange("Mailbox", { updated: [...touchedMailboxes] });
        changedTypes.add("Mailbox");
      }
    }

    const invocations: Invocation[] = [
      [
        "EmailSubmission/set",
        {
          accountId: store.accountId,
          oldState,
          newState: store.stateToken("EmailSubmission"),
          created: Object.keys(created).length > 0 ? created : null,
          updated: Object.keys(updated).length > 0 ? updated : null,
          destroyed: destroyed.length > 0 ? destroyed : null,
          notCreated: Object.keys(notCreated).length > 0 ? notCreated : null,
          notUpdated: Object.keys(notUpdated).length > 0 ? notUpdated : null,
          notDestroyed: Object.keys(notDestroyed).length > 0 ? notDestroyed : null,
        },
        callId,
      ],
    ];

    // RFC 8621 §7.5: emit implicit Email/set response with same callId when side effects ran
    if (triggeredImplicitEmailSet) {
      invocations.push([
        "Email/set",
        {
          accountId: store.accountId,
          oldState: oldEmailState,
          newState: store.stateToken("Email"),
          created: null,
          updated: emailUpdatedIds.length > 0 ? implicitEmailUpdated : null,
          destroyed: implicitEmailDestroyed.length > 0 ? implicitEmailDestroyed : null,
          notCreated: null,
          notUpdated:
            Object.keys(implicitEmailNotUpdated).length > 0 ? implicitEmailNotUpdated : null,
          notDestroyed:
            Object.keys(implicitEmailNotDestroyed).length > 0 ? implicitEmailNotDestroyed : null,
        },
        callId,
      ]);
    }

    return {
      invocations,
      mutated: didChangeSub || didChangeEmail,
    };
  }

  // --- Identity ---
  if (methodName === "Identity/get") {
    const ids = resolveCreationIdList(args.ids, createdIds);
    if (checkGetLimit(ids)) {
      return err(
        "requestTooLarge",
        `Requested ${ids!.length} objects exceeds maxObjectsInGet (${store.config.maxObjectsInGet})`,
      );
    }
    const properties = Array.isArray(args.properties) ? (args.properties as string[]) : null;
    const list: Record<string, unknown>[] = [];
    const notFound: string[] = [];

    if (ids === null) {
      for (const idObj of store.identities.values()) {
        list.push(projectProperties(idObj as unknown as Record<string, unknown>, properties));
      }
    } else {
      for (const id of ids) {
        const idObj = store.identities.get(id);
        if (idObj) {
          list.push(projectProperties(idObj as unknown as Record<string, unknown>, properties));
        } else {
          notFound.push(id);
        }
      }
    }
    return single(
      [
        "Identity/get",
        {
          accountId: store.accountId,
          state: store.stateToken("Identity"),
          list,
          notFound,
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "Identity/changes") {
    if (typeof args.sinceState !== "string") return err("invalidArguments", "Missing sinceState");
    const res = computeChanges(store, "Identity", args.sinceState, args.maxChanges);
    if (!res.ok) return err(res.error.type, res.error.description);
    return single(
      [
        "Identity/changes",
        {
          accountId: res.accountId,
          oldState: res.oldState,
          newState: res.newState,
          hasMoreChanges: res.hasMoreChanges,
          created: res.created,
          updated: res.updated,
          destroyed: res.destroyed,
        },
        callId,
      ],
      false,
    );
  }

  // --- SearchSnippet ---
  if (methodName === "SearchSnippet/get") {
    const emailIds = resolveCreationIdList(args.emailIds, createdIds) ?? [];
    const filter = isPlainObject(args.filter) ? args.filter : null;
    const terms = extractSearchTerms(filter);
    const list: Array<{ emailId: string; subject: string | null; preview: string | null }> = [];
    const notFound: string[] = [];

    for (const eid of emailIds) {
      const email = store.emails.get(eid);
      if (!email) {
        notFound.push(eid);
        continue;
      }
      list.push({
        emailId: eid,
        subject: highlightText(email.subject, terms),
        preview: highlightText(email.preview, terms),
      });
    }
    return single(
      [
        "SearchSnippet/get",
        {
          accountId: store.accountId,
          list,
          notFound,
        },
        callId,
      ],
      false,
    );
  }

  // --- ContactCard (RFC 9610) ---
  if (methodName === "ContactCard/get" || methodName === "ContactCard/changes") {
    if (!store.config.enableContacts) {
      return err("unknownMethod", "urn:ietf:params:jmap:contacts is disabled for this account");
    }
    if (methodName === "ContactCard/get") {
      const ids = resolveCreationIdList(args.ids, createdIds);
      if (checkGetLimit(ids)) {
        return err(
          "requestTooLarge",
          `Requested ${ids!.length} objects exceeds maxObjectsInGet (${store.config.maxObjectsInGet})`,
        );
      }
      const properties = Array.isArray(args.properties) ? (args.properties as string[]) : null;
      const list: Record<string, unknown>[] = [];
      const notFound: string[] = [];
      if (ids === null) {
        for (const card of store.contacts.values()) {
          list.push(projectProperties(card as unknown as Record<string, unknown>, properties));
        }
      } else {
        for (const id of ids) {
          const card = store.contacts.get(id);
          if (card) {
            list.push(projectProperties(card as unknown as Record<string, unknown>, properties));
          } else {
            notFound.push(id);
          }
        }
      }
      return single(
        [
          "ContactCard/get",
          {
            accountId: store.accountId,
            state: store.stateToken("ContactCard"),
            list,
            notFound,
          },
          callId,
        ],
        false,
      );
    }

    if (typeof args.sinceState !== "string") return err("invalidArguments", "Missing sinceState");
    const res = computeChanges(store, "ContactCard", args.sinceState, args.maxChanges);
    if (!res.ok) return err(res.error.type, res.error.description);
    return single(
      [
        "ContactCard/changes",
        {
          accountId: res.accountId,
          oldState: res.oldState,
          newState: res.newState,
          hasMoreChanges: res.hasMoreChanges,
          created: res.created,
          updated: res.updated,
          destroyed: res.destroyed,
        },
        callId,
      ],
      false,
    );
  }

  // --- PushSubscription (RFC 8620 §7.2) ---
  if (methodName === "PushSubscription/get") {
    store.expirePushSubscriptions();
    const ids = resolveCreationIdList(args.ids, createdIds);
    const properties = Array.isArray(args.properties) ? (args.properties as string[]) : null;
    // RFC 8620 §7.2.1: url and keys MUST NOT be returned; requesting them yields forbidden
    if (properties && (properties.includes("url") || properties.includes("keys"))) {
      return err("forbidden", "PushSubscription properties 'url' and 'keys' cannot be read");
    }

    const serialize = (sub: PushSubscription): Record<string, unknown> => {
      const pub: Record<string, unknown> = {
        id: sub.id,
        deviceClientId: sub.deviceClientId,
        expires: sub.expires,
        types: sub.types,
      };
      return projectProperties(pub, properties);
    };

    const list: Record<string, unknown>[] = [];
    const notFound: string[] = [];
    if (ids === null) {
      for (const sub of store.pushSubscriptions.values()) {
        list.push(serialize(sub));
      }
    } else {
      for (const id of ids) {
        const sub = store.pushSubscriptions.get(id);
        if (sub) {
          list.push(serialize(sub));
        } else {
          notFound.push(id);
        }
      }
    }

    return single(
      [
        "PushSubscription/get",
        {
          list,
          notFound,
        },
        callId,
      ],
      false,
    );
  }

  if (methodName === "PushSubscription/set") {
    store.expirePushSubscriptions();
    const created: Record<string, Record<string, unknown>> = {};
    const updated: Record<string, Record<string, unknown> | null> = {};
    const destroyed: string[] = [];
    const notCreated: Record<string, SetError> = {};
    const notUpdated: Record<string, SetError> = {};
    const notDestroyed: Record<string, SetError> = {};

    const createMap = isPlainObject(args.create) ? args.create : {};
    for (const [cid, rawSpec] of Object.entries(createMap)) {
      if (!isPlainObject(rawSpec)) {
        notCreated[cid] = { type: "invalidProperties", description: "Create entry must be an object" };
        continue;
      }
      const spec = rawSpec;
      const deviceClientId = typeof spec.deviceClientId === "string" ? spec.deviceClientId.trim() : "";
      const url = typeof spec.url === "string" ? spec.url.trim() : "";
      if (!deviceClientId || !url || (!url.startsWith("http://") && !url.startsWith("https://"))) {
        notCreated[cid] = {
          type: "invalidProperties",
          properties: [!deviceClientId ? "deviceClientId" : "url"],
          description: "Valid deviceClientId and http(s) url required",
        };
        continue;
      }
      // Fastmail allows only one live subscription per deviceClientId.
      if ([...store.pushSubscriptions.values()].some((s) => s.deviceClientId === deviceClientId)) {
        notCreated[cid] = { type: "alreadyExists" };
        continue;
      }

      let keys: PushSubscription["keys"] = null;
      if (spec.keys !== null && spec.keys !== undefined) {
        if (!isPlainObject(spec.keys)) {
          notCreated[cid] = {
            type: "invalidProperties",
            properties: ["keys"],
            description: "keys must be an object with p256dh and auth",
          };
          continue;
        }
        const k = spec.keys;
        if (typeof k.p256dh !== "string" || typeof k.auth !== "string") {
          notCreated[cid] = {
            type: "invalidProperties",
            properties: ["keys"],
            description: "keys must contain p256dh and auth base64url strings",
          };
          continue;
        }
        const keyValidation = validateWebPushKeys({ p256dh: k.p256dh, auth: k.auth });
        if (!keyValidation.ok) {
          notCreated[cid] = {
            type: "invalidProperties",
            properties: ["keys"],
            description: keyValidation.reason,
          };
          continue;
        }
        keys = { p256dh: k.p256dh, auth: k.auth };
      }

      const defaultExpires = new Date(store.nowMs + 7 * 86400 * 1000).toISOString();
      const expires = typeof spec.expires === "string" ? spec.expires : defaultExpires;
      const types = Array.isArray(spec.types) ? (spec.types as string[]) : null;

      const id = store.nextId("ps");
      createdIds[cid] = id;
      const expectedCode = `verify-${randomBytes(12).toString("hex")}`;

      const sub: PushSubscription = {
        id,
        deviceClientId,
        url,
        keys,
        verificationCode: null,
        expires,
        types,
        _expectedVerificationCode: expectedCode,
        _verified: false,
      };
      store.pushSubscriptions.set(id, sub);
      created[cid] = { id, expires };

      // Fire PushVerification webhook asynchronously (RFC 8620 §7.2.2)
      void store.dispatchPushWebhook(sub, "PushVerification", {
        "@type": "PushVerification",
        pushSubscriptionId: id,
        verificationCode: expectedCode,
      });
    }

    const updateMap = isPlainObject(args.update) ? args.update : {};
    for (const [rawId, rawPatch] of Object.entries(updateMap)) {
      const id = resolveCreationId(rawId, createdIds);
      const sub = store.pushSubscriptions.get(id);
      if (!sub) {
        notUpdated[rawId] = { type: "notFound" };
        continue;
      }
      if (!isPlainObject(rawPatch)) {
        notUpdated[rawId] = { type: "invalidProperties", description: "Update patch must be an object" };
        continue;
      }
      const patch = rawPatch;
      if ("verificationCode" in patch) {
        if (patch.verificationCode !== sub._expectedVerificationCode) {
          notUpdated[rawId] = {
            type: "invalidProperties",
            properties: ["verificationCode"],
            description: "Incorrect PushVerification code",
          };
          continue;
        }
        sub._verified = true;
      }
      if ("types" in patch) {
        sub.types = Array.isArray(patch.types) ? (patch.types as string[]) : null;
      }
      if ("expires" in patch && (typeof patch.expires === "string" || patch.expires === null)) {
        sub.expires = patch.expires;
      }
      updated[rawId] = null;
    }

    const destroyList = Array.isArray(args.destroy) ? (args.destroy as string[]) : [];
    for (const rawId of destroyList) {
      const id = resolveCreationId(rawId, createdIds);
      if (!store.pushSubscriptions.has(id)) {
        notDestroyed[rawId] = { type: "notFound" };
        continue;
      }
      store.pushSubscriptions.delete(id);
      destroyed.push(rawId);
    }

    const didChange =
      Object.keys(created).length > 0 ||
      Object.keys(updated).length > 0 ||
      destroyed.length > 0;
    if (didChange) {
      store.recordChange("PushSubscription", {
        created: Object.values(created).map((c) => String(c.id)),
        updated: Object.keys(updated).map((k) => resolveCreationId(k, createdIds)),
        destroyed: destroyed.map((k) => resolveCreationId(k, createdIds)),
      });
      changedTypes.add("PushSubscription");
    }

    return single(
      [
        "PushSubscription/set",
        {
          created: Object.keys(created).length > 0 ? created : null,
          updated: Object.keys(updated).length > 0 ? updated : null,
          destroyed: destroyed.length > 0 ? destroyed : null,
          notCreated: Object.keys(notCreated).length > 0 ? notCreated : null,
          notUpdated: Object.keys(notUpdated).length > 0 ? notUpdated : null,
          notDestroyed: Object.keys(notDestroyed).length > 0 ? notDestroyed : null,
        },
        callId,
      ],
      didChange,
    );
  }

  return err("unknownMethod", `Method ${methodName} is not supported`);
}
