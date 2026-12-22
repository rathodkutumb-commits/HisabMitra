// node --test supabase/functions/send-push/   (Node 22.18+ / 24 strips the types)
import { test } from "node:test";
import assert from "node:assert/strict";
import strings from "./strings.json" with { type: "json" };
import { formatRupees, type PushEvent, type PushItem, renderNotification, type Strings } from "./render.ts";

const S = strings as Strings;

function item(over: Partial<PushItem>, events: PushEvent[]): PushItem {
  return {
    id: 1, token: "t", language: "en", hide_amounts: true, scope: "group",
    scope_id: "g1", title: "Goa trip", events, ...over,
  };
}

const dinner: PushEvent = {
  kind: "expense_added", actor_name: "Ramesh", amount_paise: 50000, description: "Dinner",
};

test("amounts: Indian grouping, paise only when not zero", () => {
  assert.equal(formatRupees(50000), "₹500");
  assert.equal(formatRupees(12345650), "₹1,23,456.50");
  assert.equal(formatRupees(120000000), "₹12,00,000");
  assert.equal(formatRupees(99), "₹0.99");
  assert.equal(formatRupees(100000), "₹1,000");
});

test("hide amounts on: what happened only, title is the group name", () => {
  const r = renderNotification(item({}, [{ kind: "expense_added" }]), S)!;
  assert.deepEqual(r, { title: "Goa trip", body: "A new expense was added" });
});

test("hide amounts off: who, how much and what", () => {
  const r = renderNotification(item({ hide_amounts: false }, [dinner]), S)!;
  assert.equal(r.body, "Ramesh added ₹500 – Dinner");
});

test("hide amounts on never shows names, amounts or notes even if sent", () => {
  const r = renderNotification(item({ hide_amounts: true }, [dinner]), S)!;
  assert.equal(r.body, "A new expense was added");
  assert.ok(!r.body.includes("Ramesh") && !r.body.includes("500") && !r.body.includes("Dinner"));
});

test("Gujarati, both modes", () => {
  assert.equal(renderNotification(item({ language: "gu" }, [{ kind: "expense_added" }]), S)!.body,
    "નવો ખર્ચ ઉમેરાયો");
  assert.equal(renderNotification(item({ language: "gu", hide_amounts: false }, [dinner]), S)!.body,
    "Ramesh એ ₹500 ઉમેર્યા – Dinner");
});

test("several changes at once become one: N new changes", () => {
  const events = [dinner, dinner, { kind: "member_added", name: "Dada" }, dinner, dinner];
  assert.equal(renderNotification(item({}, events), S)!.body, "5 new changes");
  assert.equal(renderNotification(item({ language: "gu" }, events), S)!.body, "5 નવા ફેરફાર");
});

test("Family hisab entries say which kind", () => {
  const fam = (over: Partial<PushItem>, e: PushEvent) =>
    renderNotification(item({ scope: "family", title: "Ghar", ...over }, [e]), S)!.body;
  assert.equal(fam({}, { kind: "entry_added", entry_kind: "salary" }), "A salary entry was added");
  assert.equal(fam({}, { kind: "entry_edited", entry_kind: "contribution" }), "A contribution was edited");
  assert.equal(fam({}, { kind: "entry_deleted", entry_kind: "extra_income" }),
    "An extra income entry was deleted");
  assert.equal(fam({ language: "gu" }, { kind: "entry_added", entry_kind: "salary" }), "પગારની એન્ટ્રી ઉમેરાઈ");
  // Shown: the note, else the category (in the recipient's language), else the kind.
  const shown = { hide_amounts: false };
  assert.equal(fam(shown, { kind: "entry_added", entry_kind: "expense", actor_name: "Sita", amount_paise: 50000,
    note: "Dinner", category_name: "Food" }), "Sita added ₹500 – Dinner");
  assert.equal(fam({ ...shown, language: "gu" }, { kind: "entry_added", entry_kind: "expense", actor_name: "Sita",
    amount_paise: 50000, category_name: "Food", category_name_gu: "ખોરાક" }), "Sita એ ₹500 ઉમેર્યા – ખોરાક");
  assert.equal(fam(shown, { kind: "entry_added", entry_kind: "salary", actor_name: "Sita", amount_paise: 5000000 }),
    "Sita added ₹50,000 – Salary");
});

test("people and roles", () => {
  const fam = (over: Partial<PushItem>, e: PushEvent) =>
    renderNotification(item({ scope: "family", title: "Ghar", ...over }, [e]), S)!.body;
  assert.equal(fam({}, { kind: "member_joined" }), "A new person joined");
  assert.equal(fam({ hide_amounts: false }, { kind: "member_joined", name: "Meena", actor_name: "Meena" }),
    "Meena joined the Family hisab");
  assert.equal(fam({}, { kind: "role_changed", role: "admin" }), "A person's role was changed");
  assert.equal(fam({ hide_amounts: false }, { kind: "role_changed", role: "admin", name: "Meena" }),
    "Meena is now an admin");
  assert.equal(renderNotification(item({ hide_amounts: false },
    [{ kind: "member_removed", actor_name: "Ramesh", name: "Kiran" }]), S)!.body, "Ramesh removed Kiran");
});

test("missing pieces fall back without breaking the text", () => {
  // No actor name: "Someone".
  assert.equal(renderNotification(item({ hide_amounts: false }, [{ ...dinner, actor_name: null }]), S)!.body,
    "Someone added ₹500 – Dinner");
  // No amount where the text needs one: what happened only.
  assert.equal(renderNotification(item({ hide_amounts: false }, [{ kind: "settlement_added", actor_name: "R" }]),
    S)!.body, "A payment was recorded");
  // Unknown kind: a plain "new change".
  assert.equal(renderNotification(item({}, [{ kind: "something_new" }]), S)!.body, "There is a new change");
  // No title: the generic one.
  assert.equal(renderNotification(item({ title: null, scope: "family" }, [{ kind: "family_deleted" }]), S)!.title,
    "Family hisab");
  // Nothing to say: nothing is sent.
  assert.equal(renderNotification(item({}, []), S), null);
});

test("long or multi-line notes are cut to one short line", () => {
  const r = renderNotification(item({ hide_amounts: false },
    [{ ...dinner, description: "Dinner\nat the\tbeach " + "x".repeat(200) }]), S)!;
  assert.ok(!r.body.includes("\n"));
  assert.ok(r.body.endsWith("…"));
  assert.ok(r.body.length <= 200);
});

test("every kind the database queues has a text in both languages", () => {
  const group = ["expense_added", "expense_edited", "expense_deleted", "settlement_added", "settlement_edited",
    "settlement_deleted", "member_joined", "member_added", "member_removed", "group_renamed", "group_archived",
    "group_deleted"];
  const family = ["member_joined", "member_added", "member_removed", "family_renamed", "family_deleted"];
  for (const lang of ["en", "gu"]) {
    for (const k of group) {
      assert.ok(S[lang][`push.group.${k}.hidden`] && S[lang][`push.group.${k}.shown`], `${lang} group ${k}`);
    }
    for (const k of family) {
      assert.ok(S[lang][`push.family.${k}.hidden`] && S[lang][`push.family.${k}.shown`], `${lang} family ${k}`);
    }
    for (const k of ["entry_added", "entry_edited", "entry_deleted"]) {
      for (const kind of ["salary", "extra_income", "contribution", "expense"]) {
        assert.ok(S[lang][`push.family.${k}.${kind}`], `${lang} ${k} ${kind}`);
      }
    }
  }
});
