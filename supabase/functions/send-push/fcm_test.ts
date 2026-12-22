// node --test supabase/functions/send-push/
import { test } from "node:test";
import assert from "node:assert/strict";
import { AccessTokens, buildMessage, CHANNEL_ID, classify, send, signedAssertion } from "./fcm.ts";
import type { PushItem } from "./render.ts";

const item: PushItem = {
  id: 7, token: "device-token", language: "en", hide_amounts: true, scope: "family",
  scope_id: "f1", title: "Ghar", events: [{ kind: "entry_added", entry_kind: "salary" }],
};

async function testAccount() {
  const pair = await crypto.subtle.generateKey(
    { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
    true, ["sign", "verify"]);
  const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey));
  let bin = "";
  for (const b of der) bin += String.fromCharCode(b);
  const pem = `-----BEGIN PRIVATE KEY-----\n${btoa(bin).replace(/(.{64})/g, "$1\n")}\n-----END PRIVATE KEY-----\n`;
  return {
    publicKey: pair.publicKey,
    sa: { project_id: "hisabmitra-test", client_email: "push@test.iam", private_key: pem,
          token_uri: "https://oauth2.example/token" },
  };
}

const b64urlDecode = (s: string) =>
  Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/") + "==".slice((s.length + 2) % 4)), (c) =>
    c.charCodeAt(0));

test("the message opens the right page, uses the updates channel and stays private", () => {
  const m = buildMessage(item, { title: "Ghar", body: "A salary entry was added" }).message;
  assert.equal(m.token, "device-token");
  assert.deepEqual(m.data, { route: "family:f1", scope: "family", scope_id: "f1" });
  assert.equal(m.android.notification.channel_id, CHANNEL_ID);
  assert.equal(CHANNEL_ID, "hisabmitra_updates");
  assert.equal(m.android.notification.tag, "family:f1");
  assert.equal(m.android.collapse_key, "family:f1");
  assert.equal(m.android.notification.visibility, "PRIVATE");
  assert.deepEqual(m.notification, { title: "Ghar", body: "A salary entry was added" });
});

test("responses: sent, token gone, retry later, failed", () => {
  assert.deepEqual(classify(200, { name: "projects/x/messages/1" }), { outcome: "sent" });
  const unregistered = { error: { code: 404, status: "NOT_FOUND", details: [
    { "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError", errorCode: "UNREGISTERED" }] } };
  assert.equal(classify(404, unregistered).outcome, "unregistered");
  assert.equal(classify(400, { error: { status: "INVALID_ARGUMENT",
    message: "The registration token is not a valid FCM registration token" } }).outcome, "unregistered");
  assert.equal(classify(403, { error: { details: [{ errorCode: "SENDER_ID_MISMATCH" }] } }).outcome,
    "unregistered");
  assert.deepEqual(classify(429, { error: { details: [{ errorCode: "QUOTA_EXCEEDED" }] } }, "120"),
    { outcome: "retry", retryAfter: 120 });
  assert.equal(classify(503, null).outcome, "retry");
  assert.equal(classify(500, { error: { details: [{ errorCode: "INTERNAL" }] } }).outcome, "retry");
  assert.equal(classify(401, null).outcome, "retry");
  assert.equal(classify(400, { error: { status: "INVALID_ARGUMENT", message: "Invalid JSON payload" } }).outcome,
    "failed");
});

test("the access-token request is a valid RS256 assertion for FCM", async () => {
  const { sa, publicKey } = await testAccount();
  const jwt = await signedAssertion(sa, 1_800_000_000);
  const [h, c, s] = jwt.split(".");
  const claims = JSON.parse(new TextDecoder().decode(b64urlDecode(c)));
  assert.equal(claims.iss, "push@test.iam");
  assert.equal(claims.aud, "https://oauth2.example/token");
  assert.equal(claims.scope, "https://www.googleapis.com/auth/firebase.messaging");
  assert.equal(claims.exp - claims.iat, 3600);
  const ok = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", publicKey, b64urlDecode(s),
    new TextEncoder().encode(`${h}.${c}`));
  assert.ok(ok, "signature verifies");
});

test("send: token cached, timeout is unknown (never resent), connection error retries", async () => {
  const { sa } = await testAccount();
  let oauthCalls = 0;
  let mode: "ok" | "timeout" | "offline" = "ok";
  const fakeFetch = (async (url: string | URL | Request) => {
    const u = String(url);
    if (u.startsWith("https://oauth2.example")) {
      oauthCalls++;
      return new Response(JSON.stringify({ access_token: "at", expires_in: 3600 }), { status: 200 });
    }
    if (mode === "timeout") throw Object.assign(new Error("t"), { name: "TimeoutError" });
    if (mode === "offline") throw new TypeError("fetch failed");
    assert.ok(u.endsWith("/v1/projects/hisabmitra-test/messages:send"));
    return new Response(JSON.stringify({ name: "m" }), { status: 200 });
  }) as typeof fetch;
  const tokens = new AccessTokens(sa, fakeFetch);
  const text = { title: "Ghar", body: "x" };
  assert.equal((await send(item, text, sa, tokens, fakeFetch)).outcome, "sent");
  assert.equal((await send(item, text, sa, tokens, fakeFetch)).outcome, "sent");
  assert.equal(oauthCalls, 1, "one access token for many sends");
  mode = "timeout";
  assert.equal((await send(item, text, sa, tokens, fakeFetch)).outcome, "unknown");
  mode = "offline";
  assert.equal((await send(item, text, sa, tokens, fakeFetch)).outcome, "retry");
});
