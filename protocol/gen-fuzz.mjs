// Differential fuzz vectors: 200 seeded random op sequences over two devices, with the final state
// computed by the reference model (model.mjs). Swift and Kotlin replay them through their real
// stores and must end in the same state. Node, no deps: `node protocol/gen-fuzz.mjs`
// Deterministic: fixed seeds, so the output is byte-identical on every run (CI checks it).
import { writeFileSync } from "node:fs";
import { run, same } from "./model.mjs";

/** mulberry32: tiny seeded PRNG. */
function mulberry32(a) {
  return () => {
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// Few texts, so the same content often shows up on both devices (the twin rule). Two are secrets
// every platform's classifier agrees on (classify.json).
const TEXTS = ["alpha", "beta", "gamma", "delta", "alpha beta", "AKIAIOSFODNN7EXAMPLE", "sk-ant-api03-abcdefghijklmnopqrstuvwxyz"];
const DEVS = ["dev-a", "dev-b"];

function sequence(seed) {
  const rnd = mulberry32(seed);
  const pick = (xs) => xs[Math.floor(rnd() * xs.length)];
  const hex = (n) => Array.from({ length: n }, () => Math.floor(rnd() * 16).toString(16)).join("");
  const ids = [];
  let now = 1000;
  const steps = [];
  const n = 8 + Math.floor(rnd() * 25);
  for (let i = 0; i < n; i++) {
    now += 10; // every op gets its own time, +10 so a "+1" bump never collides with another op
    const on = pick(DEVS);
    const r = rnd();
    // Targets come from every id ever made (tombstones and the other device's too): edits on
    // them must be harmless.
    const target = ids.length ? pick(ids) : null;
    if (r < 0.32 || !target) {
      const id = `0193${hex(4)}-${hex(4)}-7${hex(3)}-8${hex(3)}-${hex(12)}`; // random order: the twin rule goes both ways
      ids.push(id);
      steps.push({ op: "upsertLocal", on, id, text: pick(TEXTS), now });
    } else if (r < 0.6) {
      steps.push({ op: "deliver", from: on, to: DEVS.find((d) => d !== on), now });
    } else if (r < 0.68) steps.push({ op: "touch", on, id: target, now });
    else if (r < 0.71) steps.push({ op: "setName", on, id: target, name: pick(["addr", "sig", null]), now });
    else if (r < 0.73) steps.push({ op: "setTemplate", on, id: target, template: rnd() < 0.7, now });
    else if (r < 0.79) steps.push({ op: "setPinned", on, id: target, pinned: rnd() < 0.7, now });
    else if (r < 0.86) steps.push({ op: "delete", on, id: target, now });
    else if (r < 0.92) steps.push({ op: "prune", on, maxItems: 1 + Math.floor(rnd() * 3), now });
    else if (r < 0.96) steps.push({ op: "clearHistory", on, now });
    else steps.push({ op: "markAllDirty", on });
  }
  // Then two full exchanges: every sequence must have converged by the end (T10: no ping-pong).
  for (const [from, to] of [["dev-a", "dev-b"], ["dev-b", "dev-a"], ["dev-a", "dev-b"], ["dev-b", "dev-a"]]) {
    now += 10;
    steps.push({ op: "deliver", from, to, now });
  }
  return { name: `fuzz ${seed}`, devices: DEVS, steps };
}

const out = [];
for (let seed = 1; out.length < 200; seed++) {
  const v = sequence(seed);
  // Expectations come from the model: what each deliver applied, and the final state of each device.
  const applied = [];
  const stores = run(v, (got, _want, at) => applied.push([at, got]));
  let k = 0;
  for (const s of v.steps) if (s.op === "deliver") s.expectApplied = applied[k++][1];
  v.exactRows = true;
  // Converged: nothing left to push, and every clip both devices hold (not a local secret or a local-only
  // prune tombstone) is the same on both.
  const [a, b] = DEVS.map((d) => stores[d]);
  const shared = (st, id) => { const r = st.rows.get(id); return r && !r.sensitive && !r.localOnly; };
  for (const st of [a, b]) if (st.pendingSync().length) throw new Error(`${v.name}: ${st.deviceId} still has pending records`);
  for (const id of a.rows.keys()) {
    if (!shared(a, id) || !shared(b, id)) continue;
    if (!same(a.rows.get(id), b.rows.get(id))) throw new Error(`${v.name}: ${id} differs between the devices`);
  }
  v.expect = Object.fromEntries(Object.entries(stores).map(([d, st]) => [d, st.state()]));
  out.push(v);
}
writeFileSync(new URL("./vectors/sync-fuzz.json", import.meta.url), "[\n" + out.map((v) => JSON.stringify(v)).join(",\n") + "\n]\n");
console.log(`fuzz vectors written: ${out.length}`);
