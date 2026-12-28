// SYNC.md made executable: one device's clip store with the same ops and merge rules as
// Store.swift/SyncStore.swift (Mac) and Store.kt (Android). gen-vectors.mjs checks it against the
// hand-written scenarios, gen-fuzz.mjs uses it to compute the expected state of random op
// sequences, and KopumiWeb/test-sync.mjs runs two of them through a real relay. Node, no deps.
// ponytail: no blobs, no secret expiry, no classifier (kind stays as given, local clips are "text").
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";

export const sha = (s) => createHash("sha256").update(s, "utf8").digest("hex");

// The model can't run the platforms' regex classifier: a text is a secret iff classify.json says so.
// Plain strings and source-less objects only: a source app is a context the model doesn't have.
const secrets = new Set(
  JSON.parse(readFileSync(new URL("./vectors/classify.json", import.meta.url)))
    .sensitive.filter((x) => typeof x === "string" || !x.sourceApp).map((x) => x.text ?? x),
);
export const isSensitive = (t) => secrets.has(t);

/** Record fields this version knows; any other key is kept as it came and sent back (T10). */
export const KNOWN = new Set(["v", "id", "createdAt", "updatedAt", "lastUsedAt", "lastUsedBy", "deviceId", "kind",
  "sourceApp", "text", "title", "titleAt", "titleSrc", "meta", "contentHash", "pinned", "pinnedAt", "derivedFrom", "deleted",
  "explicitAt", "sendTo", "name", "nameAt", "template", "templateAt"]);
export const VERSION = 2;
/** A remote stamp moves this device's clock at most this far ahead of its own (T10). */
export const SKEW_MS = 10 * 60_000;
const extraOf = (rec) => Object.fromEntries(Object.entries(rec).filter(([k]) => !KNOWN.has(k)));

/** Code point order (= UTF-8 byte order): the same on every platform, unlike JS's UTF-16 `<`. */
const cmpStr = (a, b) => Buffer.compare(Buffer.from(a, "utf8"), Buffer.from(b, "utf8"));
/** Compares tuples of numbers, booleans and strings left to right: -1, 0 or 1. */
const cmp = (a, b) => {
  for (let i = 0; i < a.length; i++) {
    const c = typeof a[i] === "string" ? cmpStr(a[i], b[i]) : (a[i] > b[i]) - (a[i] < b[i]);
    if (c) return c;
  }
  return 0;
};

const tombstoned = (r) => ({ ...r, deleted: true, text: null, title: null, meta: null, name: null, template: false, contentHash: "deleted:" + r.id });

/**
 * A new last use only has to beat the old one: tying it to the row's version would carry a skewed
 * device's version into lastUsedAt (hours ahead), which then blocks auto-copy of every newer clip.
 */
const lastUse = (row, t) => Math.max(t, row.lastUsedAt + 1);

/** A received record with v1's missing fields filled in and unknown ones set aside in `extra`. */
export function normalize(rec) {
  const r = {
    v: rec.v ?? 1, id: rec.id, createdAt: rec.createdAt, updatedAt: rec.updatedAt, lastUsedAt: rec.lastUsedAt,
    lastUsedBy: rec.lastUsedBy ?? rec.deviceId, deviceId: rec.deviceId, kind: rec.kind,
    sourceApp: rec.sourceApp ?? null, text: rec.text ?? null, title: rec.title ?? null, titleAt: rec.titleAt ?? 0,
    titleSrc: rec.titleSrc ?? (rec.title != null ? "auto" : null), meta: rec.meta ?? null,
    contentHash: rec.contentHash, pinned: !!rec.pinned, pinnedAt: rec.pinnedAt ?? 0,
    derivedFrom: rec.derivedFrom ?? null, deleted: !!rec.deleted,
    explicitAt: rec.explicitAt ?? null, sendTo: rec.sendTo ?? null,
    name: rec.name ?? null, nameAt: rec.nameAt ?? 0, template: !!rec.template, templateAt: rec.templateAt ?? 0,
    extra: extraOf(rec),
  };
  return r.deleted ? tombstoned(r) : r;
}

/** The fields a merge compares (`v` and `updatedAt` aren't: they say nothing about the content). */
const FIELDS = ["id", "createdAt", "lastUsedAt", "lastUsedBy", "deviceId", "kind", "sourceApp", "text", "title",
  "titleAt", "titleSrc", "meta", "contentHash", "pinned", "pinnedAt", "derivedFrom", "deleted", "explicitAt", "sendTo",
  "name", "nameAt", "template", "templateAt"];
export const same = (a, b) => FIELDS.every((k) => a[k] === b[k]) && isDeepStrictEqual(a.extra, b.extra);

/** T38: the later explicit send, with its target, wins. */
const sentKey = (x) => [x.explicitAt != null, x.explicitAt ?? 0, x.sendTo != null, x.sendTo ?? ""];
const takeSend = (to, from) => Object.assign(to, { explicitAt: from.explicitAt, sendTo: from.sendTo });
// T47
const nameKey = (x) => [x.nameAt, x.name != null, x.name ?? ""];
const flagKey = (x) => [x.templateAt, x.template];
const pinKey = (x) => [x.pinnedAt, x.pinned];

/**
 * Of two clips with the same content one stays: it takes what the other was given later, an explicit send
 * (T38), a name or a template flag (T47, with its pin). True if it took anything.
 */
function takeOver(to, from) {
  const later = (key) => cmp(key(from), key(to)) > 0;
  const [sent, name, flag] = [later(sentKey), from.name != null && later(nameKey), from.template && later(flagKey)];
  if (sent) takeSend(to, from);
  if ((name || flag) && from.pinned && later(pinKey)) Object.assign(to, { pinned: true, pinnedAt: from.pinnedAt });
  if (name) Object.assign(to, { name: from.name, nameAt: from.nameAt });
  if (flag) Object.assign(to, { template: true, templateAt: from.templateAt });
  return sent || name || flag;
}

/**
 * Per-field merge of two versions of one clip (normalized records), SYNC.md "Merge". Returns the merged
 * record (`updatedAt` = the greater one) and whether it differs from `r`, i.e. must be restamped and pushed.
 */
export function merge(l, r) {
  if (!l) return { record: { ...r }, needsPush: false };
  // Content is immutable: from the live side; two different live contents (never expected) by version.
  const content = l.deleted !== r.deleted ? (l.deleted ? r : l)
    : cmp([r.updatedAt, r.contentHash], [l.updatedAt, l.contentHash]) > 0 ? r : l;
  const m = { ...content, v: Math.max(l.v, r.v), updatedAt: Math.max(l.updatedAt, r.updatedAt) };
  const pick = (key) => (cmp(key(r), key(l)) > 0 ? r : l);
  const pin = pick(pinKey);
  Object.assign(m, { pinned: pin.pinned, pinnedAt: pin.pinnedAt });
  const t = pick((x) => [x.titleSrc === "user", x.titleAt, x.title != null, x.title ?? "", x.titleSrc ?? ""]);
  Object.assign(m, { title: t.title, titleAt: t.titleAt, titleSrc: t.titleSrc });
  const u = pick((x) => [x.lastUsedAt, x.lastUsedBy, x.sourceApp != null, x.sourceApp ?? ""]);
  Object.assign(m, { lastUsedAt: u.lastUsedAt, lastUsedBy: u.lastUsedBy, sourceApp: u.sourceApp });
  takeSend(m, pick(sentKey));
  const n = pick(nameKey);
  Object.assign(m, { name: n.name, nameAt: n.nameAt });
  const f = pick(flagKey);
  Object.assign(m, { template: f.template, templateAt: f.templateAt });
  // ponytail: unknown fields come whole from the newer side (a tie keeps ours: the restamp settles it).
  m.extra = r.updatedAt > l.updatedAt ? r.extra : l.extra;
  const out = l.deleted || r.deleted ? tombstoned(m) : m; // deleted is absorbing
  return { record: out, needsPush: !same(out, r) };
}

const RECORD = ["v", "updatedAt", ...FIELDS, "extra"];
/** T38's and T47's fields are left out of the JSON when unset, so records without them stay as they were. */
export const onWire = ({ explicitAt, sendTo, name, nameAt, template, templateAt, ...r }) => ({
  ...r, ...(explicitAt != null && { explicitAt }), ...(sendTo != null && { sendTo }),
  ...(name != null && { name }), ...(nameAt && { nameAt }), ...(template && { template }), ...(templateAt && { templateAt }),
});
const recordOf = (row) => Object.fromEntries(RECORD.map((k) => [k, row[k]]));

export class Store {
  constructor(deviceId) {
    this.deviceId = deviceId;
    this.rows = new Map(); // id → row, in insertion order (= SQLite rowid order)
    this.hlc = 0; // hybrid logical clock: the last stamp used or seen
  }

  /** The next stamp; `#used` makes it taken once a row was written with it. */
  #next = (now) => Math.max(now, this.hlc + 1);
  #used = (t) => { this.hlc = Math.max(this.hlc, t); };
  /** A row's new version: never below its last one (a stamp from a fast clock), so the relay takes it. */
  #bump = (row, t) => (row.updatedAt = Math.max(t, row.updatedAt + 1));

  #live = () => [...this.rows.values()].filter((r) => !r.deleted);
  #byHash = (h) => this.#live().find((r) => r.contentHash === h);

  #tombstone(rows, now, sync = true) {
    const t = this.#next(now);
    for (const row of rows) {
      Object.assign(row, tombstoned(row), { dirty: sync, localOnly: !sync });
      this.#bump(row, t);
    }
    if (rows.length) this.#used(t);
  }

  /** A local copy (Mac upsert / Android capture): same content bumps the existing clip. */
  upsertLocal({ id, text = null, image = null, now }) {
    const hash = image != null ? "image:" + sha(image) : "text:" + sha(text);
    const secret = text != null && isSensitive(text);
    const old = this.#byHash(hash);
    const t = this.#next(now);
    this.#used(t);
    if (old) {
      this.#bump(old, t);
      Object.assign(old, { lastUsedAt: lastUse(old, t), lastUsedBy: this.deviceId, dirty: true, sensitive: old.sensitive || secret });
      return old.id;
    }
    this.rows.set(id, {
      v: VERSION, id, createdAt: t, updatedAt: t, lastUsedAt: t, lastUsedBy: this.deviceId, deviceId: this.deviceId,
      kind: image != null ? "image" : "text", sourceApp: null, text, title: null, titleAt: 0, titleSrc: null,
      meta: null, contentHash: hash, pinned: false, pinnedAt: 0, derivedFrom: null, deleted: false,
      explicitAt: null, sendTo: null, name: null, nameAt: 0, template: false, templateAt: 0, extra: {},
      sensitive: secret, dirty: true, localOnly: false,
    });
    return id;
  }

  /**
   * Merges a record from another device into this one (per-field, see `merge`); same live content under
   * two ids keeps the smaller id, with the later explicit send of the two (T38). Returns the merged record
   * if anything changed here (our own smaller-id clip if it just took a send over), else null.
   */
  applyRemote(remote, now) {
    const r = normalize(remote);
    this.#used(Math.min(r.updatedAt, now + SKEW_MS)); // seen, capped: a fast clock can't drag ours far
    const row = this.rows.get(r.id);
    // A local-only (pruned) tombstone is this device's retention, not a deletion: the clip comes back.
    let local = row && !row.localOnly ? recordOf(row) : null;
    // A secret's title here is a synthetic label that never syncs: it doesn't take part.
    if (local && row.sensitive) for (const k of ["title", "titleAt", "titleSrc", "name", "nameAt", "template", "templateAt"]) local[k] = r[k];
    let { record: m, needsPush: push } = merge(local, r);
    if (local && same(m, local)) { // nothing new here: only the version and whether ours must go out
      if (push) { const t = this.#next(now); this.#bump(m, t); this.#used(t); }
      Object.assign(row, { v: m.v, updatedAt: m.updatedAt, dirty: push }); // a newer v is kept (T10 step 1)
      return null;
    }
    let took = null;
    let secret = m.text != null && isSensitive(m.text); // stored as a secret here, never pushed back
    if (!m.deleted) {
      const twin = this.#live().find((x) => x.contentHash === m.contentHash && x.id !== m.id);
      if (twin?.sensitive) secret = true;
      if (twin && twin.id < m.id) {
        if (!secret && takeOver(twin, m)) { // stamped before the tombstone: it also goes out first
          const t = this.#next(now);
          this.#bump(twin, t);
          this.#used(t);
          twin.dirty = true;
          took = recordOf(twin);
        }
        m = tombstoned(m);
        push = true;
      } else if (twin) {
        if (!secret && takeOver(m, twin)) push = true;
        this.#tombstone([twin], now);
      }
    }
    if (push) { const t = this.#next(now); this.#bump(m, t); this.#used(t); }
    const next = { ...m, sensitive: (row?.sensitive ?? false) || (secret && !m.deleted), dirty: push, localOnly: false };
    if (row) Object.assign(row, next);
    else this.rows.set(r.id, next);
    return took ?? m;
  }

  /** Retention is per device: clips beyond maxItems become local-only tombstones (never pushed). */
  prune(maxItems, now) {
    const victims = this.#live().filter((r) => !r.pinned).sort((a, b) => b.lastUsedAt - a.lastUsedAt).slice(maxItems);
    this.#tombstone(victims, now, false);
  }

  /** Dirty rows that may leave the device, oldest edit first (ties: insertion order). */
  pendingSync() {
    return [...this.rows.values()]
      .filter((r) => r.dirty && (!r.sensitive || (r.deleted && r.deviceId !== this.deviceId)))
      .sort((a, b) => a.updatedAt - b.updatedAt)
      // Unknown fields go back as they came; a newer v is never down-converted.
      .map((row) => { const { extra, v, ...rec } = recordOf(row); return { ...extra, ...onWire(rec), v: Math.max(v, VERSION) }; });
  }

  markSynced(records) {
    for (const r of records) {
      const row = this.rows.get(r.id);
      if (row && row.updatedAt === r.updatedAt) row.dirty = false;
    }
  }

  markAllDirty() { for (const r of this.#live()) r.dirty = true; }

  // Edits act on live clips only: a tombstone (above all a local-only prune one) never changes again here.
  // The edited field's stamp is the row's new version (last use: see lastUse).
  #edit(id, now, f) {
    const r = this.rows.get(id);
    if (!r || r.deleted) return;
    const t = this.#next(now);
    f(r, this.#bump(r, t), t);
    r.dirty = true;
    this.#used(t);
  }
  delete(id, now) { const r = this.rows.get(id); if (r && !r.deleted) this.#tombstone([r], now); }
  setPinned(id, pinned, now) { this.#edit(id, now, (r, at) => Object.assign(r, { pinned, pinnedAt: at })); }
  /** T47: naming also pins (once); taking the name off leaves the pin. Never on a secret. */
  setName(id, name, now) {
    const r = this.rows.get(id);
    if (!r || r.sensitive || (r.name === name && (name == null || r.pinned))) return;
    this.#edit(id, now, (r, at) => Object.assign(r, { name, nameAt: at }, name != null && !r.pinned && { pinned: true, pinnedAt: at }));
  }
  setTemplate(id, template, now) {
    const r = this.rows.get(id);
    if (!r || r.sensitive || r.template === template) return;
    this.#edit(id, now, (r, at) => Object.assign(r, { template, templateAt: at }, template && !r.pinned && { pinned: true, pinnedAt: at }));
  }
  touch(id, now) { this.#edit(id, now, (r, at, t) => Object.assign(r, { lastUsedAt: lastUse(r, t), lastUsedBy: this.deviceId })); }
  clearHistory(now) { this.#tombstone(this.#live().filter((r) => !r.pinned), now); }

  /** What the vectors compare: display order, every row, and what would be pushed. */
  state() {
    const live = this.#live().sort((a, b) => b.pinned - a.pinned || b.lastUsedAt - a.lastUsedAt).map((r) => r.id);
    const rows = {};
    for (const r of [...this.rows.values()].sort((a, b) => (a.id < b.id ? -1 : 1))) {
      const { deleted, pinned, pinnedAt, text, sensitive, updatedAt, lastUsedAt, lastUsedBy, deviceId } = r;
      rows[r.id] = { deleted, pinned, pinnedAt, text, sensitive, updatedAt, lastUsedAt, lastUsedBy, deviceId };
      // A secret's stored title is the platform's synthetic label, which the model doesn't make.
      if (!sensitive) Object.assign(rows[r.id], { title: r.title, titleSrc: r.titleSrc, name: r.name, template: r.template });
    }
    return { live, rows, pending: this.pendingSync().map((r) => r.id).sort() };
  }
}

// T11 freshness and echo constants: Swift and Kotlin read them from vectors/freshness.json, so drift fails.
export const FRESH_MS = 2 * 60_000; // a remote copy older than this never takes over the clipboard
export const FUTURE_MS = SKEW_MS; // nor one stamped further ahead than the clock-skew cap
export const LIVE_MS = 10_000; // a pull counts as live within this of the WS hint that started it
export const ECHO_MS = 10_000; // our own write coming back within this is skipped
export const ECHO_RING = 8; // our last writes remembered
export const APPEARED = ["Screenshot", "Saved image", "com.apple.screenshot.launcher"];

/**
 * T11: may this pulled record replace the local clipboard? Only a fresh copy last used on another device
 * (`lastUsedBy`, T10), after our own last copy, that arrived live (a WS hint, not a wake or periodic
 * catch-up). Text or a copied image; never a delete, a template (T47) or a picture that only appeared. Files are a platform
 * rule (the Mac never, Android once the file itself is here), so no vector has one.
 */
export function shouldApply(r, me, after, now, live) {
  const age = now - r.lastUsedAt;
  return live && !r.deleted && !r.template && (r.lastUsedBy ?? r.deviceId) !== me
    && (r.text != null || r.kind === "image")
    && !(r.kind === "image" && APPEARED.includes(r.sourceApp ?? ""))
    && r.lastUsedAt > after && age >= -FUTURE_MS && age <= FRESH_MS;
}

/** The clip a device puts on its clipboard after a pull (Mac remotePick, Android clipboardPick): the newest one that qualifies. */
export function pick(records, me, after, now, live = true) {
  return records.filter((r) => shouldApply(r, me, after, now, live)).sort((a, b) => b.lastUsedAt - a.lastUsedAt)[0];
}

/** The echo ring: our last ECHO_RING writes as {key, id, at}; a key or id seen within ECHO_MS is our own write. */
export const echoAdd = (ring, key, id, at) => [...ring, { key, id, at }].slice(-ECHO_RING);
export const isEcho = (ring, key, id, now) =>
  ring.some((e) => ((key != null && e.key === key) || (id != null && e.id === id)) && Math.abs(now - e.at) < ECHO_MS);

/** Runs one vector's steps on fresh model stores. Returns stores by device id. */
export function run(vector, check = () => {}) {
  const stores = Object.fromEntries(vector.devices.map((d) => [d, new Store(d)]));
  vector.steps.forEach((s, i) => {
    const st = stores[s.on ?? vector.devices[0]];
    const at = `${vector.name} step ${i} (${s.op})`;
    switch (s.op) {
      case "upsertLocal": st.upsertLocal(s); break;
      case "applyRemote": check(st.applyRemote(s.record, s.now) != null, s.expectChanged, at); break;
      case "prune": st.prune(s.maxItems, s.now); break;
      case "markAllDirty": st.markAllDirty(); break;
      case "pendingSync": {
        const recs = st.pendingSync();
        check(recs.map((r) => r.id).sort(), [...s.expectIds].sort(), at);
        // expectJson: id → fields the pushed record's JSON must hold (unknown ones included).
        for (const [id, want] of Object.entries(s.expectJson ?? {})) {
          const got = recs.find((r) => r.id === id) ?? {};
          check(Object.fromEntries(Object.keys(want).map((k) => [k, got[k]])), want, at);
        }
        break;
      }
      case "ackSynced": st.markSynced(st.pendingSync().filter((r) => s.ids.includes(r.id))); break;
      case "delete": st.delete(s.id, s.now); break;
      case "setPinned": st.setPinned(s.id, s.pinned, s.now); break;
      case "setName": st.setName(s.id, s.name, s.now); break;
      case "setTemplate": st.setTemplate(s.id, s.template, s.now); break;
      case "touch": st.touch(s.id, s.now); break;
      case "clearHistory": st.clearHistory(s.now); break;
      case "saveBlob": break; // blobs aren't modelled
      case "deliver": {
        const from = stores[s.from], to = stores[s.to];
        const batch = from.pendingSync();
        const merged = batch.map((r) => to.applyRemote(r, s.now)).filter(Boolean);
        from.markSynced(batch);
        check(merged.map((r) => r.id).sort(), s.expectApplied, at);
        // expectPick: what the receiver would put on its clipboard (`pickAfter` = its own last copy, `live`
        // = arrived by a WS hint, default true).
        if ("expectPick" in s) check(pick(merged, s.to, s.pickAfter ?? 0, s.now, s.live ?? true)?.id ?? null, s.expectPick, at);
        break;
      }
      default: throw new Error(`${at}: unknown op`);
    }
  });
  return stores;
}
