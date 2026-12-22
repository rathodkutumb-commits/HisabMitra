// Firebase Cloud Messaging HTTP v1: access token, message shape and what a
// response means. Uses only Web APIs (fetch, crypto.subtle), so it runs in
// the Edge Function and under `node --test`.
//
// Never log tokens, the service account or notification text here.

import type { PushItem, Rendered } from "./render.ts";

/** Android channel the app creates ("Group & family updates"). */
export const CHANNEL_ID = "hisabmitra_updates";

export type ServiceAccount = {
  project_id: string;
  client_email: string;
  private_key: string;
  token_uri: string;
};

export type Outcome = "sent" | "retry" | "unregistered" | "failed" | "unknown";

export type Classified = { outcome: Outcome; retryAfter?: number };

/** Reads the service-account key (JSON) from the function's secret. */
export function parseServiceAccount(raw: string | undefined): ServiceAccount | null {
  if (!raw) return null;
  try {
    const j = JSON.parse(raw);
    if (typeof j.project_id !== "string" || typeof j.client_email !== "string" ||
        typeof j.private_key !== "string") {
      return null;
    }
    return {
      project_id: j.project_id,
      client_email: j.client_email,
      private_key: j.private_key,
      token_uri: typeof j.token_uri === "string" ? j.token_uri : "https://oauth2.googleapis.com/token",
    };
  } catch {
    return null;
  }
}

function base64url(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

// A copy backed by a plain ArrayBuffer (what crypto.subtle's types expect).
const utf8 = (s: string) => Uint8Array.from(new TextEncoder().encode(s));

function pemToDer(pem: string) {
  const b64 = pem.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

/** A signed RS256 JWT asking Google for an FCM access token. */
export async function signedAssertion(sa: ServiceAccount, nowSeconds: number): Promise<string> {
  const header = base64url(utf8(JSON.stringify({ alg: "RS256", typ: "JWT" })));
  const claims = base64url(utf8(JSON.stringify({
    iss: sa.client_email,
    scope: "https://www.googleapis.com/auth/firebase.messaging",
    aud: sa.token_uri,
    iat: nowSeconds,
    exp: nowSeconds + 3600,
  })));
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToDer(sa.private_key),
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, utf8(`${header}.${claims}`));
  return `${header}.${claims}.${base64url(new Uint8Array(signature))}`;
}

/** Caches the OAuth access token until shortly before it expires. */
export class AccessTokens {
  private token: string | null = null;
  private expiresAt = 0;
  private readonly sa: ServiceAccount;
  private readonly fetchFn: typeof fetch;

  constructor(sa: ServiceAccount, fetchFn: typeof fetch = fetch) {
    this.sa = sa;
    this.fetchFn = fetchFn;
  }

  async get(): Promise<string> {
    const now = Math.floor(Date.now() / 1000);
    if (this.token && now < this.expiresAt - 60) return this.token;
    const assertion = await signedAssertion(this.sa, now);
    const res = await this.fetchFn(this.sa.token_uri, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
        assertion,
      }).toString(),
      signal: AbortSignal.timeout(10_000),
    });
    if (!res.ok) throw new Error(`oauth_${res.status}`);
    const j = await res.json();
    this.token = String(j.access_token);
    this.expiresAt = now + Number(j.expires_in ?? 3600);
    return this.token;
  }

  /** FCM said the token was refused (401): fetch a new one next time. */
  forget(): void {
    this.token = null;
  }
}

/** `group:<id>` / `family:<id>`: what the app opens when tapped. */
export function routeOf(item: PushItem): string {
  return `${item.scope}:${item.scope_id}`;
}

/**
 * The FCM message. One notification per group / Family hisab stays in the
 * shade (tag): a newer one replaces it, so a repeated send never shows
 * twice. Private on the lock screen, like reminders.
 */
export function buildMessage(item: PushItem, text: Rendered) {
  const route = routeOf(item);
  return {
    message: {
      token: item.token,
      notification: { title: text.title, body: text.body },
      data: { route, scope: item.scope, scope_id: item.scope_id },
      android: {
        priority: "HIGH",
        ttl: "86400s",
        collapse_key: route,
        notification: {
          channel_id: CHANNEL_ID,
          tag: route,
          visibility: "PRIVATE",
          notification_priority: "PRIORITY_HIGH",
          default_sound: true,
        },
      },
    },
  };
}

function fcmErrorCode(body: unknown): string | null {
  const details = (body as { error?: { details?: unknown[] } })?.error?.details;
  if (!Array.isArray(details)) return null;
  for (const d of details) {
    const code = (d as { errorCode?: unknown })?.errorCode;
    if (typeof code === "string") return code;
  }
  return null;
}

function retryAfterSeconds(header: string | null): number | undefined {
  if (!header) return undefined;
  const n = Number(header);
  if (Number.isFinite(n) && n >= 0) return Math.ceil(n);
  const when = Date.parse(header);
  return Number.isNaN(when) ? undefined : Math.max(0, Math.ceil((when - Date.now()) / 1000));
}

/** What an FCM response means for this delivery. */
export function classify(status: number, body: unknown, retryAfter: string | null = null): Classified {
  if (status >= 200 && status < 300) return { outcome: "sent" };
  const code = fcmErrorCode(body);
  const message = String((body as { error?: { message?: unknown } })?.error?.message ?? "");
  if (code === "UNREGISTERED" || status === 404) return { outcome: "unregistered" };
  if (code === "SENDER_ID_MISMATCH") return { outcome: "unregistered" };
  if (status === 400 && /registration token/i.test(message)) return { outcome: "unregistered" };
  if (status === 429 || code === "QUOTA_EXCEEDED" || status >= 500 || code === "UNAVAILABLE" ||
      code === "INTERNAL" || status === 401) {
    return { outcome: "retry", retryAfter: retryAfterSeconds(retryAfter) };
  }
  return { outcome: "failed" };
}

/**
 * Sends one message. A request that timed out may have reached FCM, so it
 * is `unknown` (never sent again); a request that could not be made at all
 * is retried.
 */
export async function send(
  item: PushItem,
  text: Rendered,
  sa: ServiceAccount,
  tokens: AccessTokens,
  fetchFn: typeof fetch = fetch,
): Promise<Classified> {
  let accessToken: string;
  try {
    accessToken = await tokens.get();
  } catch {
    return { outcome: "retry" };
  }
  let res: Response;
  try {
    res = await fetchFn(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${accessToken}` },
      body: JSON.stringify(buildMessage(item, text)),
      signal: AbortSignal.timeout(10_000),
    });
  } catch (e) {
    const name = (e as { name?: string })?.name;
    return { outcome: name === "TimeoutError" || name === "AbortError" ? "unknown" : "retry" };
  }
  let body: unknown = null;
  try {
    body = await res.json();
  } catch {
    // Not JSON: the status decides.
  }
  if (res.status === 401) tokens.forget();
  return classify(res.status, body, res.headers.get("retry-after"));
}
