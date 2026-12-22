export type ApnsEnvironment = "production" | "sandbox";
export type ChannelType = "alert" | "sync" | "dual";
export type ChannelState = "pendingVerification" | "active";
export type PushKind = "alert" | "sync";

export interface Env {
  PUSH_CHANNEL_DO: DurableObjectNamespace;
  APNS_TOKEN_DO: DurableObjectNamespace;

  /** High-entropy server master secret used to statelessly derive per-device HMAC keys. */
  FASTERMAIL_MASTER_SECRET: string;

  /** Apple Push Notification Service PKCS#8 .p8 private key PEM. */
  FASTERMAIL_APNS_PRIVATE_KEY_P8: string;
  APNS_KEY_ID: string;
  APNS_TEAM_ID: string;
  APNS_TOPIC?: string;

  /** Optional thin HTTP/2 forwarder URL fallback for APNs delivery. */
  FASTERMAIL_APNS_FORWARDER_URL?: string;
  FASTERMAIL_APNS_FORWARDER_AUTH?: string;

  /** Apple App Attest App ID: "<TEAM_ID>.com.davidsansome.fastermail" (required when DEV_MODE !== "true"). */
  APP_ATTEST_APP_ID?: string;

  /** Base64 SPKI of the trusted Apple App Attest Root CA certificate. */
  APP_ATTEST_ROOT_CA_SPKI_BASE64?: string;

  /** Dev-mode App Attest bypass (ONLY active when DEV_MODE === "true"). */
  DEV_MODE?: string;
  FASTERMAIL_DEV_ATTEST_BYPASS_SECRET?: string;

  /** Comma-separated list of revoked device IDs. */
  FASTERMAIL_DENIED_DEVICE_IDS?: string;

  /** Comma-separated list of this Worker's own hostnames for SSRF loop prevention. */
  WORKER_HOSTNAMES?: string;

  /** Optional configurable per-device rate limits (requests per minute). */
  IMG_RATE_LIMIT_PER_MIN?: string;
  UNSUB_RATE_LIMIT_PER_MIN?: string;
  REGISTER_RATE_LIMIT_PER_MIN?: string;
}

export interface BufferedVerification {
  kind: PushKind;
  ciphertextBase64: string;
  contentEncoding?: string;
  encryption?: string;
  cryptoKey?: string;
  contentType?: string;
  receivedAt: number;
}

export interface PendingSyncState {
  firstReceivedAt: number;
  lastReceivedAt: number;
  coalescedCount: number;
}

/**
 * Server-side attested App Attest key stored inside PushChannelDO under `attest:<keyId>`.
 */
export interface AttestedKeyRecord {
  keyId: string;
  deviceId: string;
  publicKeySpkiBase64: string;
  signCounter: number;
  attestedAt: number;
  environment: "production" | "development";
  activeChannelIds: string[];
}

export interface AttestChallengeRecord {
  challenge: string;
  createdAt: number;
  expiresAt: number;
}

/**
 * Channel metadata stored in PushChannelDO. Never holds email content or RFC 8291 private/auth
 * keys. The Fastmail token is stored apart from this record, encrypted (see inboxCheck.ts).
 */
export interface ChannelRecord {
  channelId: string;
  generation: number;
  deviceId: string;
  deviceToken: string;
  apnsEnvironment: ApnsEnvironment;
  channelType: ChannelType;
  state: ChannelState;
  attestedKeyId?: string;
  createdAt: number;
  updatedAt: number;
  pendingExpiresAt?: number;
  activatedAt?: number;

  // Rate limiting for alert channel (timestamps in ms within last 60s)
  alertTimestamps: number[];

  // Trailing-edge coalescing state for sync channel
  lastSyncSentAt?: number;
  pendingSync?: PendingSyncState;

  // Health & APNs backoff tracking (kept strictly separate from alarm 5xx retries)
  sentAlertCount: number;
  sentSyncCount: number;
  lastAlertAt?: number;
  lastSyncAt?: number;
  lastApnsStatus?: number;
  lastApnsReason?: string;
  backoffUntil?: number;
  consecutiveBackoffs: number;
  alarmErrorRetries: number;
}

export interface RegisterRequestBody {
  deviceId?: string;
  deviceToken: string;
  apnsEnvironment: ApnsEnvironment;
  channelType?: ChannelType;
  /** Lets the Worker check whether new mail is in the Inbox before alerting. */
  fastmail?: { accountId: string; token: string };
}

export interface ActivateRequestBody {
  channelId: string;
  deviceId?: string;
}

export interface ChannelStatusResponse {
  exists: boolean;
  channelId: string;
  state?: ChannelState;
  channelType?: ChannelType;
  apnsEnvironment?: ApnsEnvironment;
  createdAt?: number;
  activatedAt?: number;
  sentAlertCount?: number;
  sentSyncCount?: number;
  lastAlertAt?: number;
  lastSyncAt?: number;
  pendingSyncCount?: number;
  bufferedVerificationCount?: number;
  lastApnsStatus?: number;
  lastApnsReason?: string;
  backoffUntil?: number;
}

export interface ApnsSendResult {
  ok: boolean;
  status: number;
  apnsId?: string;
  reason?: string;
  shouldDeleteChannel?: boolean;
  shouldBackoff?: boolean;
  shouldRefreshToken?: boolean;
  retryAfterSeconds?: number;
}

export const DEFAULT_APNS_TOPIC = "com.davidsansome.fastermail";
export const ALERT_RATE_LIMIT_PER_MINUTE = 10;
export const ALERT_RATE_WINDOW_MS = 60_000;
export const SYNC_COALESCE_INTERVAL_MS = 120_000; // 2 minutes
export const PENDING_VERIFICATION_TTL_MS = 15 * 60_000; // 15 minutes
export const ATTEST_CHALLENGE_TTL_MS = 5 * 60_000; // 5 minutes
export const APNS_JWT_ROTATION_SECONDS = 30 * 60; // 30 minutes
export const APNS_JWT_MIN_REFRESH_SECONDS = 20 * 60; // Apple 20-min floor against TooManyProviderTokenUpdates
export const MAX_WEBHOOK_BODY_BYTES = 16 * 1024; // 16 KB safety cap on incoming JMAP push bodies
export const MAX_APNS_PAYLOAD_BYTES = 4096;
export const MAX_IMAGE_BYTES = 10 * 1024 * 1024; // 10 MB hard streaming cap
export const MAX_EXP_AHEAD_SECONDS = 14 * 24 * 60 * 60; // 14 days
export const MAX_REDIRECT_HOPS = 3;
