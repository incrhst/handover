// Tests for the staff roster add-on (spec section 20): node --test test/
"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("fs");
const path = require("path");
const C = require("../app/web/core.js");
const { check } = require("./minischema.cjs");

const root = path.join(__dirname, "..");
const json = p => JSON.parse(fs.readFileSync(path.join(root, p), "utf8"));
const sample = () => json("site/examples/sample.handover");
const today = "2026-11-30";   // a Monday
const valid = h => assert.deepEqual(C.validate(h).errors, []);
/* A handover with a roster: Ranger (Security, Thu and Fri, avoids public holidays), Marcus (relief for Security), Dwayne (Grounds, Mon to Wed) */
function villa() {
  let h = sample();
  const run = (op, args) => { h = C.rosterChange(h, op, args, { date: today, at: today + "T09:00:00Z" }).h; };
  run("start", {});
  run("save_person", { name: "Ranger", role: "Security", days: ["thu", "fri"], shift: "6pm–6am", avoid_holidays: true });
  run("save_person", { name: "Marcus", type: "relief", shift: "6pm–6am", relief_for: ["Security"] });
  run("save_person", { name: "Dwayne", role: "Grounds", days: ["mon", "tue", "wed"], shift: "7am–3pm" });
  run("add_holidays", { preset: "jm" });
  return h;
}
const change = (h, op, args, o) => C.rosterChange(h, op, args, Object.assign({ date: today }, o)).h;
const flag = (h, date, key) => C.rosterAttention(h, today).find(f => f.date === date && f.key === key);

test("a roster lives in the file, raises it to 1.5, validates against the schema and logs each change", () => {
  const h = villa();
  assert.equal(h.handover, "1.5");
  valid(h);
  assert.deepEqual(check(json("site/schema/v1.json"), h), []);
  assert.deepEqual(check(json("site/schema/v1.5.json"), h), []);
  assert.deepEqual(h.addons.roster.roles, [{ id: "security", name: "Security", relief: ["marcus"] }, { id: "grounds", name: "Grounds" }]);
  assert.match(h.history[h.history.length - 1].text, /^Changed the roster in the app: 12 public holidays added/);
  assert.equal(C.usesMinor(h), 5);
  const old = sample(); old.handover = "1.4"; old.addons = { roster: {} };
  assert.ok(C.validate(old).warnings.some(w => /says "1\.4" but uses 1\.5 fields/.test(w)));
});

test("someone who avoids public holidays is flagged on one, and the first relief option is offered in their place", () => {
  let h = villa();
  const f = flag(h, "2026-12-25", "hol:ranger");
  assert.equal(f.severity, "warn");
  assert.equal(f.fixes[0].label, "Put Marcus on");
  assert.deepEqual(f.fixes[0].args, { person: "marcus", date: "2026-12-25", as: "security", shift: "6pm–6am", instead_of: "ranger" });
  assert.equal(f.fixes[f.fixes.length - 1].op, "accept");
  // take the swap: Marcus covers, the Ranger is off for the holiday, and nothing is left to decide that day
  h = change(h, f.fixes[0].op, f.fixes[0].args);
  const r = C.roster(h), st = p => C.rosterStatus(r, r.staff.find(x => x.id === p), "2026-12-25");
  assert.deepEqual([st("marcus").on, st("marcus").as], [true, "security"]);
  assert.deepEqual([st("ranger").on, st("ranger").reason], [false, "holiday"]);
  assert.ok(!C.rosterAttention(h, today).some(x => x.date === "2026-12-25"));
  valid(h);
});

test("relief options are offered in the order named, and a role's own staff can't be its relief", () => {
  let h = change(villa(), "set_relief", { role: "security", relief: ["dwayne", "marcus"] });
  const f = flag(h, "2026-12-25", "hol:ranger");
  assert.deepEqual(f.fixes.slice(0, 2).map(x => x.label), ["Put Dwayne on", "Put Marcus on"]);
  assert.throws(() => change(h, "set_relief", { role: "security", relief: ["ranger"] }), /already works as Security/);
  assert.throws(() => change(h, "set_relief", { role: "security", relief: ["nobody"] }), /No one on the roster/);
});

test("a role left short is a gap; with every relief option busy the flag says so; accepting it stops the flag", () => {
  let h = change(villa(), "take_off", { person: "ranger", date: "2026-12-03", reason: "sick" });
  let f = flag(h, "2026-12-03", "gap:security");
  assert.equal(f.severity, "crit");
  assert.match(f.text, /^No Security cover: Ranger is off sick\./);
  assert.equal(f.fixes[0].label, "Put Marcus on");
  h = change(h, "put_on", { person: "marcus", date: "2026-12-03", as: "grounds" });
  f = flag(h, "2026-12-03", "gap:security");
  assert.match(f.text, /Every Security relief option is already working that day/);
  assert.equal(f.fixes.length, 1);
  h = change(h, "accept", { date: "2026-12-03", flag: "gap:security" });
  assert.ok(!flag(h, "2026-12-03", "gap:security"));
  assert.throws(() => change(h, "take_off", { person: "ranger", date: "2026-12-07", reason: "sick" }), /doesn't usually work on Mon 7 Dec/);
  valid(h);
});

test("a role with no relief named says so; a guest stay below a role's minimum is flagged", () => {
  let h = change(villa(), "take_off", { person: "dwayne", date: "2026-12-01", reason: "leave" });
  assert.match(flag(h, "2026-12-01", "gap:grounds").text, /No relief is named for Grounds yet\./);
  h = change(h, "set_guest_minimum", { role: "grounds", count: 2 });
  h = change(h, "add_guests", { from: "2026-12-08", to: "2026-12-07", label: "Family of 6" });
  assert.deepEqual(C.roster(h).guests[0], { id: "stay-2026-12-07", from: "2026-12-07", to: "2026-12-08", label: "Family of 6" });
  const f = flag(h, "2026-12-07", "guest:grounds");
  assert.equal(f.severity, "info");
  assert.match(f.text, /Guests in \(Family of 6\): 1 of 2 Grounds on\./);
  valid(h);
});

test("removing a person takes them off relief lists and out of the changes", () => {
  let h = change(villa(), "put_on", { person: "marcus", date: "2026-12-05", as: "security" });
  h = change(h, "remove_person", { person: "marcus" });
  const r = C.roster(h);
  assert.equal(r.roles.find(x => x.id === "security").relief, undefined);
  assert.equal(r.changes.length, 0);
  assert.throws(() => change(h, "remove_role", { role: "security" }), /Move or remove Security's regular staff first/);
  valid(h);
});

test("the roster refuses secrets, like every other part of the file", () => {
  assert.throws(() => change(villa(), "save_person", { name: "Gate", role: "Security", days: ["mon"], shift: "PIN is 4821" }), /password, PIN, code or key/);
});

test("the week reads as a message to paste into WhatsApp", () => {
  const h = change(villa(), "put_on", { person: "marcus", date: "2026-12-25", instead_of: "ranger" });
  assert.equal(C.rosterText(h, "2026-12-21", "marcus"), "Hi Marcus, your shifts for the week of Mon 21 Dec:\n\nFri 25 Dec: 6pm–6am (covering Security), Christmas Day");
  assert.match(C.rosterText(h, "2026-12-21", null, "Olive Branch"), /^Olive Branch, week of Mon 21 Dec\n\nMon 21 Dec\n• Dwayne 7am–3pm/);
  const s = C.rosterSummary(h, "2026-12-21");
  assert.equal(s.double_time_shifts_this_week, 1);
  assert.deepEqual(s.roles[0].relief_in_order, [{ person: "marcus", name: "Marcus" }]);
});

test("two people changing the roster on a shared folder: both changes are kept", () => {
  const base = villa();
  const mine = change(base, "take_off", { person: "ranger", date: "2026-12-03", reason: "sick" }, { at: today + "T10:00:00Z" });
  const theirs = change(base, "add_guests", { from: "2026-12-10", to: "2026-12-12", label: "Owners" }, { at: today + "T10:05:00Z" });
  const r = C.mergeHandover(base, mine, theirs);
  assert.deepEqual(r.conflicts, []);
  assert.equal(r.h.history.filter(x => /roster/.test(x.text)).length, C.roster(base) && base.history.filter(x => /roster/.test(x.text)).length + 2);
  assert.equal(C.roster(r.h).changes.length, 1);
  assert.equal(C.roster(r.h).guests.length, 1);
  valid(r.h);
});

test("a merge where one side removed a person the other named as relief stays valid", () => {
  const base = villa();
  const mine = change(base, "remove_person", { person: "marcus" }, { at: today + "T10:00:00Z" });
  const theirs = change(base, "put_on", { person: "marcus", date: "2026-12-05", as: "security" }, { at: today + "T10:05:00Z" });
  const r = C.mergeHandover(base, mine, theirs);
  valid(r.h);
  assert.ok(!C.roster(r.h).staff.some(p => p.id === "marcus"));
  assert.ok(!C.roster(r.h).changes.some(c => c.person === "marcus"));
});

test("the newcomer copy keeps the roster without the outgoing person's accepted flags", () => {
  const h = change(change(villa(), "take_off", { person: "ranger", date: "2026-12-03", reason: "sick" }), "accept", { date: "2026-12-03", flag: "gap:security" });
  const n = C.exportProfile(h, "newcomer");
  assert.equal(n.addons.roster.accepted, undefined);
  assert.equal(n.addons.roster.staff.length, 3);
  assert.equal(h.addons.roster.accepted.length, 1);
});

test("validation catches a roster that doesn't add up, and keeps add-ons it doesn't know", () => {
  const h = villa();
  h.addons["stock-count"] = { items: [{ id: "x" }] };
  valid(h);
  const bad = JSON.parse(JSON.stringify(h)), r = bad.addons.roster;
  r.roles[0].relief = ["ranger", "ghost"];
  r.staff.push({ id: "ann", name: "Ann", days: ["mon"] });
  r.changes = [{ id: "2026-12-03-ranger", date: "2026-12-03", person: "ranger", off: "sick", as: "security" }, { id: "wrong", date: "2026-12-04", person: "ranger", off: "nap" }];
  r.holidays[0].id = "xmas";
  const e = C.validate(bad).errors.join("\n");
  [/roles\[0\]\.relief\[0\]: Ranger already works as Security/, /roles\[0\]\.relief\[1\]: no one on the roster has id "ghost"/, /staff\[3\]\.role: required for regular staff/,
    /changes\[0\]: give either off/, /changes\[1\]\.off: must be one of/, /changes\[1\]\.id: must be 2026-12-04-ranger/, /holidays\[0\]\.id: must be the date/].forEach(re => assert.match(e, re));
  const odd = sample(); odd.addons = { "Not An Id": {} };
  assert.match(C.validate(odd).errors.join("\n"), /an add-on name is lowercase/);
});
