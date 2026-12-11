// SYNC.md made executable: one device's clip store with the same ops and merge rules as
// Store.swift/SyncStore.swift (Mac) and Store.kt (Android). gen-vectors.mjs checks it against the
// hand-written scenarios, gen-fuzz.mjs uses it to compute the expected state of random op
// sequences, and KopumiWeb/test-sync.mjs runs two of them through a real relay. Node, no deps.
// ponytail: no blobs, no secret expiry, no classifier (kind stays as given, local clips are "text").
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";

export const sha = (s) => createHash("sha256").update(s, "utf8").digest("hex");

// The model can't run the platforms' regex classifier: a text is a secret iff classify.json says so.
// Plain strings and source-less objects only: a source app is a context the model doesn't have.
const secrets = new Set(
  JSON.parse(readFileSync(new URL("./vectors/classify.json", import.meta.url)))
    .sensitive.filter((x) => typeof x === "string" || !x.sourceApp).map((x) => x.text ?? x),
);
export const isSensitive = (t) => secrets.has(t);

/** Record fields this version knows; any other key is kept as it came and sent back (T10). */
export const KNOWN = new Set(["v", "id", "createdAt", "updatedAt", "lastUsedAt", "deviceId", "kind", "sourceApp",
  "text", "title", "meta", "contentHash", "pinned", "derivedFrom", "deleted"]);
export const VERSION = 1;
const extraOf = (rec) => Object.fromEntries(Object.entries(rec).filter(([k]) => !KNOWN.has(k)));

/** (updatedAt, deviceId) order: the greater version wins. */
const newer = (r, ts, dev) => r.updatedAt > ts || (r.updatedAt === ts && r.deviceId > dev);

export class Store {
  constructor(deviceId) {
    this.deviceId = deviceId;
    this.rows = new Map(); // id → row, in insertion order (= SQLite rowid order)
  }

  #live = () => [...this.rows.values()].filter((r) => !r.deleted);
  #byHash = (h) => this.#live().find((r) => r.contentHash === h);

  #tombstone(row, now, sync = true) {
    Object.assign(row, { deleted: true, text: null, title: null, meta: null, contentHash: "deleted:" + row.id });
    row.updatedAt = now;
    row.dirty = sync;
  }

  /** A local copy (Mac upsert / Android capture): same content bumps the existing clip. */
  upsertLocal({ id, text = null, image = null, now }) {
    const hash = image != null ? "image:" + sha(image) : "text:" + sha(text);
    const secret = text != null && isSensitive(text);
    const old = this.#byHash(hash);
    if (old) {
      Object.assign(old, { lastUsedAt: now, updatedAt: now, dirty: true, sensitive: old.sensitive || secret });
      return old.id;
    }
    this.rows.set(id, {
      id, createdAt: now, updatedAt: now, lastUsedAt: now, deviceId: this.deviceId,
      kind: image != null ? "image" : "text", sourceApp: null, text, title: null, meta: null,
      contentHash: hash, pinned: false, derivedFrom: null, deleted: false, v: VERSION, extra: {}, sensitive: secret, dirty: true,
    });
    return id;
  }

  /** Last writer wins; same live content under two ids keeps the smaller id. Returns "changed". */
  applyRemote(remote, now) {
    const local = this.rows.get(remote.id);
    if (local && !newer(remote, local.updatedAt, local.deviceId)) return false;
    const r = { ...remote };
    if (r.deleted) Object.assign(r, { text: null, title: null, meta: null, contentHash: "deleted:" + r.id });
    let dirty = false;
    let secret = r.text != null && isSensitive(r.text); // stored as a secret here, never pushed back
    if (!r.deleted) {
      const twin = this.#live().find((x) => x.contentHash === r.contentHash && x.id !== r.id);
      if (twin?.sensitive) secret = true;
      if (twin && twin.id < r.id) {
        Object.assign(r, { deleted: true, text: null, title: null, meta: null, contentHash: "deleted:" + r.id });
        r.updatedAt = Math.max(now, remote.updatedAt + 1);
        dirty = true;
      } else if (twin) this.#tombstone(twin, Math.max(now, twin.updatedAt + 1));
    }
    const row = {
      id: r.id, createdAt: r.createdAt, updatedAt: r.updatedAt, lastUsedAt: r.lastUsedAt, deviceId: r.deviceId,
      kind: r.kind, sourceApp: r.sourceApp ?? null, text: r.text ?? null, title: r.title ?? null,
      meta: r.meta ?? null, contentHash: r.contentHash, pinned: !!r.pinned, derivedFrom: r.derivedFrom ?? null,
      deleted: !!r.deleted, v: r.v ?? 1, extra: extraOf(r),
      sensitive: (local?.sensitive ?? false) || (secret && !r.deleted), dirty,
    };
    if (local) Object.assign(local, row);
    else this.rows.set(r.id, row);
    return true;
  }

  /** Retention is per device: clips beyond maxItems become local-only tombstones (never pushed). */
  prune(maxItems, now) {
    const victims = this.#live().filter((r) => !r.pinned).sort((a, b) => b.lastUsedAt - a.lastUsedAt).slice(maxItems);
    for (const r of victims) this.#tombstone(r, now, false);
  }

  /** Dirty rows that may leave the device, oldest edit first (ties: insertion order). */
  pendingSync() {
    return [...this.rows.values()]
      .filter((r) => r.dirty && (!r.sensitive || (r.deleted && r.deviceId !== this.deviceId)))
      .sort((a, b) => a.updatedAt - b.updatedAt)
      // Unknown fields go back as they came; a newer v is never down-converted.
      .map(({ sensitive, dirty, extra, v, ...rec }) => ({ ...extra, ...rec, v: Math.max(v, VERSION) }));
  }

  markSynced(records) {
    for (const r of records) {
      const row = this.rows.get(r.id);
      if (row && row.updatedAt === r.updatedAt) row.dirty = false;
    }
  }

  markAllDirty() { for (const r of this.#live()) r.dirty = true; }

  // Edits act on live clips only: a tombstone (above all a local-only prune one) never changes again here.
  #edit(id, now, f) {
    const r = this.rows.get(id);
    if (r && !r.deleted) { f(r); r.updatedAt = now; r.dirty = true; }
  }
  delete(id, now) { const r = this.rows.get(id); if (r && !r.deleted) this.#tombstone(r, now); }
  setPinned(id, pinned, now) { this.#edit(id, now, (r) => (r.pinned = pinned)); }
  touch(id, now) { this.#edit(id, now, (r) => (r.lastUsedAt = now)); }
  clearHistory(now) { for (const r of this.#live()) if (!r.pinned) this.#tombstone(r, now); }

  /** What the vectors compare: display order, every row, and what would be pushed. */
  state() {
    const live = this.#live().sort((a, b) => b.pinned - a.pinned || b.lastUsedAt - a.lastUsedAt).map((r) => r.id);
    const rows = {};
    for (const r of [...this.rows.values()].sort((a, b) => (a.id < b.id ? -1 : 1))) {
      const { deleted, pinned, text, sensitive, updatedAt, lastUsedAt, deviceId } = r;
      rows[r.id] = { deleted, pinned, text, sensitive, updatedAt, lastUsedAt, deviceId };
    }
    return { live, rows, pending: this.pendingSync().map((r) => r.id).sort() };
  }
}

/** Runs one vector's steps on fresh model stores. Returns stores by device id. */
export function run(vector, check = () => {}) {
  const stores = Object.fromEntries(vector.devices.map((d) => [d, new Store(d)]));
  vector.steps.forEach((s, i) => {
    const st = stores[s.on ?? vector.devices[0]];
    const at = `${vector.name} step ${i} (${s.op})`;
    switch (s.op) {
      case "upsertLocal": st.upsertLocal(s); break;
      case "applyRemote": check(st.applyRemote(s.record, s.now), s.expectChanged, at); break;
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
      case "touch": st.touch(s.id, s.now); break;
      case "clearHistory": st.clearHistory(s.now); break;
      case "saveBlob": break; // blobs aren't modelled
      case "deliver": {
        const from = stores[s.from], to = stores[s.to];
        const batch = from.pendingSync();
        const applied = batch.filter((r) => to.applyRemote(r, s.now)).map((r) => r.id).sort();
        from.markSynced(batch);
        check(applied, s.expectApplied, at);
        break;
      }
      default: throw new Error(`${at}: unknown op`);
    }
  });
  return stores;
}
