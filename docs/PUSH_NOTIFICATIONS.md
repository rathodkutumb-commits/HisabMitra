# Push notifications: group & family updates (app 1.4.0)

When someone changes a shared group or Family hisab, everyone else in it
who has the app gets a notification, even with the app closed. Supabase
stays the backend and the only store of records; Firebase Cloud Messaging
(FCM) only carries the notification to the phone.

## How it works

```
apply_group_op / apply_family_op / accept_invitation / set_family_member_role
        │  (the user's save, unchanged)
        ▼
sync_events / family_sync_events ──AFTER INSERT trigger──► push_events (queue)
                                                              │
pg_cron every 10 s ─► push_kick() ─pg_net─► Edge Function `send-push`
                                                              │
                         push_claim() ◄───────────────────────┤
                         (recipients decided now)             │
                                                              ▼
                                  FCM HTTP v1 ─► phone ─► push_report()
```

- **Trigger** (`_push_enqueue_group` / `_push_enqueue_family`): works out
  what happened from the feed event and the entity's previous event, and
  inserts one queue row, keyed by the client's `op_id` (or `seq:<n>` for
  server changes without one). It swallows its own errors: a notification
  can never fail or slow down a save.
- **Batching**: `push_claim` waits until a group / Family hisab has been
  quiet for 5 s (at most 60 s), then makes one batch: one notification per
  recipient phone ("5 new changes" when there are several).
- **Recipients**: active people of that group / Family hisab with an
  account (`user_id` set, status `active`, not deleted), except whoever
  made the change (all their phones), with a token and the switch on.
  Checked again just before each send.
- **Delivery**: claims are serialised, so nothing is sent twice by two
  runs. 429 / 5xx / connection failures retry after 30 s, 2, 8 and 32 min.
  A send that timed out, or a run that died midway, is marked `unknown` and
  never repeated. Tokens FCM reports as unregistered are removed. Changes
  still unsent after an hour (the sender was down) expire: nobody gets a
  late pile of old news.
- **Text**: written by the function in the recipient's language from
  `l10n/{en,gu}/push.json` (exported to `supabase/functions/send-push/
  strings.json` by `tool/build_l10n.dart`). With "hide amounts" on, the
  database sends the function no amounts, names or notes at all.
- **Phone**: channel "Group & family updates" (`hisabmitra_updates`),
  private on the lock screen, one notification per group / Family hisab
  (a newer one replaces it). Tapping opens it only for a signed-in member.

### What notifies

| | Notifies | Never |
|---|---|---|
| Group | expense added / edited / deleted; payment added / edited / deleted; member joined, added, removed; group renamed, archived, deleted | bills; creating a group; restoring an archived group; renaming a person; description / type edits |
| Family hisab | money entry (salary, extra income, contribution, expense) added / edited / deleted; person joined, added, removed; role changed; renamed; deleted | bills; creating it; starting balance; editing a person's name or phone |
| Either | — | account-deletion clean-up (`prepare_account_deletion` sets a transaction-local flag) |

Shared groups cannot be deleted or have payments edited today (the app and
`apply_group_op` refuse); the trigger handles both in case that changes.
Nobody can "leave" by themselves yet; removal covers it.

### Texts

| Hide amounts | Example |
|---|---|
| On (default) | **Goa trip** — A new expense was added |
| Off | **Goa trip** — Ramesh added ₹500 – Dinner |
| Several changes | **Ghar** — 5 new changes |

## Setup you do yourself

Status 2026-12-22: steps 1–4 done (Firebase project, key in Supabase,
migration applied, function deployed, Vault set, `GOOGLE_SERVICES_JSON` in
GitHub); a test call from the database returned 200. Never commit, log or
paste into chat the service-account key or the shared secret;
`google-services.json` also stays out of git.

### 1. Firebase project

1. Open <https://console.firebase.google.com> → **Create a project** →
   name it `HisabMitra`. **Turn Google Analytics off** (not used).
2. Project overview → **Add app** → **Android**:
   - Android package name: `com.hisabmitra.app`
   - App nickname: `HisabMitra`
   - SHA-1: leave empty (not needed for FCM).
   - **Register app**.
3. **Download `google-services.json`**. Skip the "Add Firebase SDK" steps
   (the app already has them). Keep the file somewhere private, not in the
   repository.
4. Project settings (gear) → **Cloud Messaging**: check that **Firebase
   Cloud Messaging API (V1)** says *Enabled*. If not, use its ⋮ menu →
   *Manage API in Google Cloud Console* → **Enable**. (The legacy API is not
   used.)

### 2. Service-account key (only for Supabase)

Least privilege (recommended):

1. Google Cloud Console (<https://console.cloud.google.com>), same project →
   **IAM & Admin → Service Accounts → Create service account**: name
   `hisabmitra-push`.
2. Role: **Firebase Cloud Messaging API Admin**
   (`roles/firebasecloudmessaging.admin`) → Done.
3. Open the account → **Keys → Add key → Create new key → JSON**. A file
   downloads.

(Simpler but broader: Firebase → Project settings → Service accounts →
*Generate new private key*. That key has full Firebase admin rights.)

4. Supabase Dashboard → **Edge Functions → Secrets → Add new secret**:
   - Name `FCM_SERVICE_ACCOUNT_JSON`, value: the **whole content** of that
     JSON file.
5. Delete the downloaded key file (or move it into a password manager). It
   must not stay in Downloads, the repository or any chat.

### 3. Supabase (in this order, when you decide to go live)

1. **Database**: apply `supabase/migrations/20261222000000_push_notifications.sql`
   (`supabase db push`). It enables `pg_net` and `pg_cron` and schedules
   `hisabmitra-push` every 10 s. Apps 1.3.x keep working unchanged.
2. **Shared secret** (set or replace it without typing it anywhere; the
   two copies must be byte-for-byte equal). PowerShell, in `Mobile/`:
   ```powershell
   $s = node -e "process.stdout.write(require('crypto').randomBytes(32).toString('hex'))"
   npx supabase secrets set "PUSH_FUNCTION_SECRET=$s" --project-ref <project-ref>
   # first time: vault.create_secret('…', 'push_function_secret') instead
   Set-Clipboard "select vault.update_secret((select id from vault.secrets where name = 'push_function_secret'), '$s');"
   ```
   Paste and run that in the SQL editor, clear the editor, then
   `Remove-Variable s; Set-Clipboard -Value " "` and redeploy the function.
   The function's URL goes into Vault once:
   ```sql
   select vault.create_secret('https://<project-ref>.supabase.co/functions/v1/send-push', 'push_function_url');
   ```
   Check: `encode(extensions.digest(decrypted_secret, 'sha256'), 'hex')` of
   `push_function_secret` equals the digest Supabase shows for
   `PUSH_FUNCTION_SECRET`.
3. **Function**: `supabase functions deploy send-push --no-verify-jwt`
   (the shared secret is its only key: user and anon JWTs are refused).
4. Check:
   ```sql
   select jobname, schedule, active from cron.job where jobname = 'hisabmitra-push';
   select status, count(*) from public.push_deliveries group by status;
   ```
   Function logs show only counts, e.g. `push_run {"sent":3,...}`.

### 4. GitHub (release builds)

Repository → Settings → Secrets and variables → Actions → **New repository
secret**: `GOOGLE_SERVICES_JSON` = the content of `google-services.json`.
The release workflow writes it to `android/app/`, checks it is the config
for `com.hisabmitra.app` (and not a service-account key), and deletes it
afterwards. Without the secret the APK still builds, with push off (the
run shows a warning).

For a local build with push, copy the file to `android/app/google-services.json`
(git-ignored). Without it, debug and release builds work with push off.

### 5. Rollout order

Migration → function + secrets + Vault → release 1.4.0. Until phones run
1.4.0 nobody has a token, so nothing is sent; 1.3.x phones are unaffected.

## Testing

- SQL: `bash tool/run_supabase_tests.sh` (`70_push_test.sql`: recipients,
  actor / outsiders / removed / name-only excluded, group vs Family hisab
  isolation, one notification per op, quiet-window batching, retries,
  never twice, token moves, nobody reads tokens or the queue, a broken
  queue never fails a save).
- Function: `node --test "supabase/functions/send-push/*_test.ts"` (texts
  in both languages, hide amounts on / off, FCM responses, the signed
  OAuth assertion); `deno check supabase/functions/*/index.ts`.
- App: `test/features/push/push_controller_test.dart`,
  `test/widget/push_settings_test.dart`.

### Two-phone checklist

Phones **A** (Ramesh) and **B** (Sita), both on a 1.4.0 release built with
`GOOGLE_SERVICES_JSON`, both members of group **Goa trip** and Family hisab
**Ghar**. B keeps "Hide amounts in notifications" on unless a step says
otherwise. Allow a few seconds up to ~20 s per notification.

| # | Do | Expect |
|---|---|---|
| 1 | Install 1.4.0 fresh on B, sign in | No permission question on this first launch. On the next launch: the "Get group & family updates" sheet once → **Continue** → Android's dialog → Allow. |
| 2 | A creates a new group | After the group opens, A sees the sheet (once per phone). |
| 3 | **App open**: B on the Home screen; A adds ₹500 "Dinner" to Goa trip | B: "Goa trip — A new expense was added"; Goa trip on B shows the expense. A's phones: nothing. |
| 4 | **Background**: B presses Home; A edits the expense | B: "An expense was edited"; opening B shows the change. |
| 5 | **Closed**: B swipes HisabMitra away from recent apps (not *Force stop*, which blocks all push on Android); A deletes the expense | B gets "An expense was deleted"; tapping opens Goa trip directly. |
| 6 | B: Settings → Hide amounts **off**; A adds ₹250 "Tea" | B: "Ramesh added ₹250 – Tea". |
| 7 | B: language **ગુજરાતી**; A adds an expense | Text in Gujarati. |
| 8 | A in airplane mode adds 3 expenses, then goes online | B: one notification, "3 new changes". |
| 9 | A adds a salary to Ghar | B: "Ghar — A salary entry was added"; tap opens Ghar. |
| 10 | A attaches a bill to an expense | B: nothing. |
| 11 | B: Settings → Group & family updates **off**; A adds an expense | B: nothing. Turn it back on. |
| 12 | **After sign-out**: B signs out; A adds an expense | B: nothing. B signs in again; A adds another | B gets it again. |
| 13 | **After being removed**: A removes Sita from Ghar (People) | B gets nothing for later Ghar changes. Tapping an older Ghar notification on B opens the app without Ghar. |
| 14 | (Optional) another account C signs in on phone B | C gets nothing from Goa trip or Ghar unless C is a member. |

Afterwards: `select status, count(*) from public.push_deliveries group by status;`
should show `sent`, and maybe `dropped` (switch off / removed); `failed`
or many `unknown` rows need a look at the function logs.

## Known limits

- Android delivers nothing to an app the user has *force-stopped* until it
  is opened again (an Android rule).
- With the app closed, the change is synced when the app is opened (Android
  shows the notification by itself; the app is not started for it).
- A phone that signs out while offline keeps a valid token until the app
  next starts (it deletes it then) or another account signs in on it.
- firebase_messaging 17 marks the token calls deprecated in favour of
  registration by Firebase Installation ID. The app keeps FCM tokens
  (what the server's HTTP v1 `token` target takes); moving both sides to
  FIDs is a later change.
