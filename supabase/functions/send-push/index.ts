// Supabase Edge Function: sends queued group / Family hisab notifications
// through Firebase Cloud Messaging.
//
// Called only by the database (pg_cron → push_kick() → pg_net) with the
// shared secret in `x-push-secret`. App users and anonymous requests are
// refused: deploy with --no-verify-jwt and the secret is the only key.
//
//   push_claim()  → deliveries due now, recipients decided by the database
//   FCM HTTP v1   → one message per phone
//   push_report() → sent / retry later / token gone / failed
//
// Secrets (Supabase → Edge Functions → Secrets; never in git or logs):
//   PUSH_FUNCTION_SECRET      same value as Vault secret push_function_secret
//   FCM_SERVICE_ACCOUNT_JSON  the Firebase service-account key (JSON)
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by the runtime.
//
// Deploy: supabase functions deploy send-push --no-verify-jwt
import { createClient } from "jsr:@supabase/supabase-js@2";
import strings from "./strings.json" with { type: "json" };
import { type PushItem, renderNotification, type Strings } from "./render.ts";
import { AccessTokens, type Outcome, parseServiceAccount, send } from "./fcm.ts";

const json = (body: Record<string, unknown>, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

/** Compares secrets without leaking their length or content through timing. */
async function sameSecret(given: string, expected: string): Promise<boolean> {
  const digest = async (s: string) =>
    new Uint8Array(await crypto.subtle.digest("SHA-256", Uint8Array.from(new TextEncoder().encode(s))));
  const [a, b] = await Promise.all([digest(given), digest(expected)]);
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0 && given.length > 0;
}

/** Runs [work] over [items], at most [limit] at a time. */
async function pool<T, R>(items: T[], limit: number, work: (item: T) => Promise<R>): Promise<R[]> {
  const results = new Array<R>(items.length);
  let next = 0;
  const runners = Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (next < items.length) {
      const i = next++;
      results[i] = await work(items[i]);
    }
  });
  await Promise.all(runners);
  return results;
}

let tokens: AccessTokens | null = null;

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  const secret = Deno.env.get("PUSH_FUNCTION_SECRET");
  if (!secret) return json({ error: "server_misconfigured" }, 500);
  if (!(await sameSecret(req.headers.get("x-push-secret") ?? "", secret))) {
    return json({ error: "forbidden" }, 403);
  }

  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const sa = parseServiceAccount(Deno.env.get("FCM_SERVICE_ACCOUNT_JSON"));
  if (!url || !serviceKey || !sa) return json({ error: "server_misconfigured" }, 500);
  tokens ??= new AccessTokens(sa);

  const db = createClient(url, serviceKey, { auth: { persistSession: false } });
  const counts: Record<Outcome, number> = { sent: 0, retry: 0, unregistered: 0, failed: 0, unknown: 0 };
  const stopAt = Date.now() + 40_000;

  while (Date.now() < stopAt) {
    const { data, error } = await db.rpc("push_claim", { p_limit: 100, p_quiet_seconds: 5 });
    if (error) {
      console.error("push_claim failed", error.code);
      return json({ error: "claim_failed" }, 500);
    }
    const items = (data ?? []) as PushItem[];
    if (items.length === 0) break;

    const results = await pool(items, 10, async (item) => {
      const text = renderNotification(item, strings as Strings);
      if (!text) return { id: item.id, outcome: "failed" as Outcome };
      const r = await send(item, text, sa, tokens!);
      return {
        id: item.id,
        outcome: r.outcome,
        retry_after: r.retryAfter ?? null,
        // Only for removing a token FCM no longer knows (never logged).
        token: r.outcome === "unregistered" ? item.token : null,
      };
    });
    for (const r of results) counts[r.outcome]++;

    const { error: reportError } = await db.rpc("push_report", { p_results: results });
    if (reportError) {
      // These deliveries stay `sending` and become `unknown`: never re-sent.
      console.error("push_report failed", reportError.code);
      return json({ error: "report_failed" }, 500);
    }
  }

  // Counts only: no tokens, names, amounts or texts.
  console.log("push_run", JSON.stringify(counts));
  return json({ ok: true, ...counts });
});
