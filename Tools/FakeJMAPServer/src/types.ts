export const JMAP_CORE_CAPABILITY = "urn:ietf:params:jmap:core";
export const JMAP_MAIL_CAPABILITY = "urn:ietf:params:jmap:mail";
export const JMAP_SUBMISSION_CAPABILITY = "urn:ietf:params:jmap:submission";
export const JMAP_CONTACTS_CAPABILITY = "urn:ietf:params:jmap:contacts";

export type JMAPDataType =
  | "Mailbox"
  | "Thread"
  | "Email"
  | "EmailSubmission"
  | "Identity"
  | "ContactCard"
  | "PushSubscription";

export type Invocation = [string, Record<string, unknown>, string];

export interface JMAPRequest {
  using: string[];
  methodCalls: Invocation[];
  createdIds?: Record<string, string>;
}

export interface JMAPResponse {
  methodResponses: Invocation[];
  createdIds?: Record<string, string>;
  sessionState: string;
}

export interface SetError {
  type: string;
  description?: string;
  properties?: string[];
}

export interface Mailbox {
  id: string;
  name: string;
  parentId: string | null;
  role: string | null;
  sortOrder: number;
  totalEmails: number;
  unreadEmails: number;
  totalThreads: number;
  unreadThreads: number;
  myRights: {
    mayReadItems: boolean;
    mayAddItems: boolean;
    mayRemoveItems: boolean;
    maySetSeen: boolean;
    maySetKeywords: boolean;
    mayCreateChild: boolean;
    mayRename: boolean;
    maySubmit: boolean;
    mayDelete: boolean;
  };
  isSubscribed: boolean;
  color?: string | null;
}

export interface Thread {
  id: string;
  emailIds: string[];
}

export interface EmailAddress {
  name: string | null;
  email: string;
}

export interface EmailHeader {
  name: string;
  value: string;
}

export interface EmailBodyPart {
  partId: string | null;
  blobId: string | null;
  size: number;
  headers: EmailHeader[];
  name: string | null;
  type: string;
  charset: string | null;
  disposition: string | null;
  cid: string | null;
  language: string[] | null;
  location: string | null;
  subParts?: EmailBodyPart[] | null;
}

export interface EmailBodyValue {
  value: string;
  isEncodingProblem: boolean;
  isTruncated: boolean;
}

export interface StoredEmail {
  id: string;
  blobId: string;
  threadId: string;
  mailboxIds: Record<string, boolean>;
  keywords: Record<string, boolean>;
  size: number;
  receivedAt: string;
  messageId: string[] | null;
  inReplyTo: string[] | null;
  references: string[] | null;
  sender: EmailAddress[] | null;
  from: EmailAddress[] | null;
  to: EmailAddress[] | null;
  cc: EmailAddress[] | null;
  bcc: EmailAddress[] | null;
  replyTo: EmailAddress[] | null;
  subject: string | null;
  sentAt: string | null;
  hasAttachment: boolean;
  preview: string;
  headers: EmailHeader[];
  bodyStructure: EmailBodyPart;
  bodyValues: Record<string, EmailBodyValue>;
  textBody: EmailBodyPart[];
  htmlBody: EmailBodyPart[];
  attachments: EmailBodyPart[];
}

export interface EnvelopeAddress {
  email: string;
  parameters: Record<string, string | null> | null;
}

export interface Envelope {
  mailFrom: EnvelopeAddress;
  rcptTo: EnvelopeAddress[];
}

export interface EmailSubmission {
  id: string;
  identityId: string;
  emailId: string;
  threadId: string;
  envelope: Envelope | null;
  sendAt: string;
  undoStatus: "pending" | "final" | "canceled";
  deliveryStatus: Record<
    string,
    {
      smtpReply: string;
      delivered: "queued" | "yes" | "no" | "unknown";
      displayed: "unknown" | "yes";
    }
  > | null;
  dsnBlobIds: string[];
  mdnBlobIds: string[];
}

export interface Identity {
  id: string;
  name: string;
  email: string;
  replyTo: EmailAddress[] | null;
  bcc: EmailAddress[] | null;
  textSignature: string;
  htmlSignature: string;
  mayDelete: boolean;
}

export interface ContactCard {
  id: string;
  uid: string;
  kind: string;
  name: {
    full?: string;
    components?: Array<{ kind: string; value: string }>;
  };
  emails?: Record<string, { address: string; contexts?: Record<string, boolean> }>;
  organizations?: Record<string, { name: string }>;
  nicknames?: Record<string, { name: string }>;
  media?: Record<string, { "@type"?: string; kind: string; blobId?: string; mediaType?: string }>;
}

export interface PushSubscription {
  id: string;
  deviceClientId: string;
  url: string;
  keys: {
    p256dh: string;
    auth: string;
  } | null;
  verificationCode: string | null;
  expires: string | null;
  types: string[] | null;
  // Internal fields (never serialized directly in PushSubscription/get)
  _expectedVerificationCode: string;
  _verified: boolean;
}

export interface StoredBlob {
  blobId: string;
  accountId: string;
  type: string;
  name: string;
  data: Buffer;
}

export interface ChangeEntry {
  state: number;
  created: string[];
  updated: string[];
  destroyed: string[];
}

export interface TestConfig {
  latencyMs: number;
  mailboxMode: "labels" | "folders";
  failNextStatus: number | null;
  failNextRetryAfter: number | null;
  commitThenDrop: boolean;
  cannotCalculateChangesTypes: string[];
  maxObjectsInGet: number;
  maxCallsInRequest: number;
  maxSizeRequest: number;
  maxDelayedSend: number;
  enableContacts: boolean;
  deviceMasterSecret: string;
  deviceKeys: Record<string, string>;
  proxyUseFakeClock: boolean;
}

export interface RecordedPush {
  timestamp: string;
  subscriptionId: string;
  url: string;
  type: "PushVerification" | "StateChange";
  encrypted: boolean;
  statusCode: number | null;
  error?: string;
  payloadPreview: Record<string, unknown>;
}

export interface RecordedTrackerHit {
  timestamp: string;
  path: string;
  query: string;
}

export interface RecordedUnsubHit {
  timestamp: string;
  target: string;
  body: string;
}

export interface FixtureAsset {
  name: string;
  mimeType: string;
  data: Buffer;
}
