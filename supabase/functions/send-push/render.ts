// Notification text for one delivery, in the recipient's language.
//
// Pure (no Deno or network APIs) so it runs under `node --test` as well as
// in the Edge Function. Texts come from l10n/{en,gu}/push.json via
// tool/build_l10n.dart (strings.json).

export type PushEvent = {
  kind: string;
  // Present only when the recipient shows amounts in notifications:
  actor_name?: string | null;
  amount_paise?: number | null;
  description?: string | null;
  note?: string | null;
  category_name?: string | null;
  category_name_gu?: string | null;
  name?: string | null;
  // Always present (no names or amounts):
  entry_kind?: string | null;
  role?: string | null;
};

export type PushItem = {
  id: number;
  token: string;
  language: string;
  hide_amounts: boolean;
  scope: "group" | "family";
  scope_id: string;
  title: string | null;
  events: PushEvent[];
};

export type Strings = Record<string, Record<string, string>>;

export type Rendered = { title: string; body: string };

const ENTRY_KINDS = ["salary", "extra_income", "contribution", "expense"];

/** ₹500, ₹1,23,456.50 (Indian grouping; paise only when not zero). */
export function formatRupees(paise: number): string {
  const negative = paise < 0;
  const abs = Math.abs(Math.trunc(paise));
  const rupees = Math.floor(abs / 100).toString();
  const fraction = abs % 100;
  let grouped = rupees;
  if (rupees.length > 3) {
    const head = rupees.slice(0, -3);
    const tail = rupees.slice(-3);
    grouped = head.replace(/\B(?=(\d{2})+(?!\d))/g, ",") + "," + tail;
  }
  const paisePart = fraction === 0 ? "" : "." + fraction.toString().padStart(2, "0");
  return (negative ? "-" : "") + "₹" + grouped + paisePart;
}

/** One line, at most [max] characters. */
function clean(text: string | null | undefined, max: number): string {
  const t = (text ?? "").replace(/\s+/g, " ").trim();
  return t.length <= max ? t : t.slice(0, max - 1).trimEnd() + "…";
}

function fill(template: string, values: Record<string, string>): string {
  return template.replace(/\{(\w+)\}/g, (_, key: string) => values[key] ?? "");
}

/** The text for one event, or null when the strings have none for it. */
function eventText(item: PushItem, e: PushEvent, t: Record<string, string>, lang: string): string | null {
  const base = `push.${item.scope}.${e.kind}`;
  const entryKind = ENTRY_KINDS.includes(e.entry_kind ?? "") ? e.entry_kind! : "expense";
  const isEntry = item.scope === "family" && e.kind.startsWith("entry_");
  const hidden = isEntry ? t[`${base}.${entryKind}`] : t[`${base}.hidden`];
  if (item.hide_amounts) return hidden ?? null;

  const shownKey = e.kind === "role_changed"
    ? `${base}.${e.role === "admin" ? "admin" : "member"}`
    : `${base}.shown`;
  const shown = t[shownKey];
  if (!shown) return hidden ?? null;

  const category = lang === "gu" ? (e.category_name_gu || e.category_name) : e.category_name;
  const detail = isEntry
    ? clean(e.note || category || t[`push.family.kind.${entryKind}`], 60)
    : clean(e.description, 60);
  const values: Record<string, string> = {
    actor: clean(e.actor_name, 40) || t["push.someone"],
    amount: typeof e.amount_paise === "number" ? formatRupees(e.amount_paise) : "",
    name: clean(e.name, 40),
    detail,
  };
  // A text needs what it shows; without it say only what happened.
  for (const key of ["amount", "name", "detail"]) {
    if (shown.includes(`{${key}}`) && !values[key]) return hidden ?? null;
  }
  return fill(shown, values);
}

/**
 * Title: the group / Family hisab name. Body: what happened, or "N new
 * changes" when the batch holds more than one change. Null when there is
 * nothing to say (nothing is sent then).
 */
export function renderNotification(item: PushItem, strings: Strings): Rendered | null {
  const lang = item.language === "gu" ? "gu" : "en";
  const t = strings[lang];
  const events = item.events ?? [];
  if (!t || events.length === 0) return null;
  const title = clean(item.title, 80) ||
    t[item.scope === "group" ? "push.groupTitle" : "push.familyTitle"];
  const body = events.length > 1
    ? fill(t["push.many"], { count: String(events.length) })
    : eventText(item, events[0], t, lang) ?? t["push.changed"];
  return { title, body: clean(body, 200) };
}
